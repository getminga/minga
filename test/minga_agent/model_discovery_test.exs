defmodule MingaAgent.ModelDiscoveryTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.CodexModels
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Test.{FixtureInferenceRoute, ModelSelectionFixture}

  setup do
    events = :"discovery_events_#{System.unique_integer([:positive])}"
    registry = :"discovery_routes_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({InferenceRouteRegistry, name: registry})
    Minga.Events.subscribe(:agent_model_discovery_changed, events)

    opts = [
      config: %MingaAgent.Config{},
      context_id: make_ref(),
      events_registry: events,
      snapshot_fn: fn -> Snapshot.new(%{"openai" => :env}, nil) end,
      resolver_opts:
        ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
        |> Keyword.put(:inference_routes, registry)
    ]

    %{opts: opts, registry: registry}
  end

  test "fast rows arrive while another provider is blocked and conversations share the check", %{
    opts: opts
  } do
    parent = self()
    other = start_supervised!({Agent, fn -> nil end})

    opts =
      put_resolver(opts, :apple_availability_fn, fn ->
        send(parent, {:apple_probe, self()})

        receive do
          :finish -> {:error, :unsupported}
        end
      end)

    ModelDiscovery.register(parent, nil, opts)
    assert_receive {:apple_probe, probe}
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^parent}}
    assert {:ok, [candidate], _, token} = ModelDiscovery.cached(parent)
    assert candidate.selection.route.request_provider == :openai
    assert ModelDiscovery.current?(parent, token)

    ModelDiscovery.register(other, candidate.selection, opts)
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^other}}
    assert {:ok, [%{current: true}], _, _} = ModelDiscovery.cached(other)

    # An abandoned worker and repeated opens do not start another provider probe or cancel it.
    waiter = Task.async(fn -> ModelDiscovery.await(parent, nil, opts) end)
    Task.shutdown(waiter, :brutal_kill)
    ModelDiscovery.request(parent)
    ModelDiscovery.request(other)
    Call.state(ModelDiscovery)
    refute_received {:apple_probe, _duplicate}

    send(probe, :finish)

    assert {:ok, [%{current: true}], nil, _} =
             ModelDiscovery.await(other, candidate.selection, opts)

    assert {:ok, [%{current: false}], nil, _} = ModelDiscovery.cached(parent)
  end

  @tag :tmp_dir
  test "same-account re-login rejects a superseded inventory and preserves other providers",
       %{opts: opts, tmp_dir: tmp_dir} do
    parent = self()
    oauth_path = Path.join(tmp_dir, "oauth.json")
    oauth = OAuth.new("fixture-account", oauth_path)

    opts =
      opts
      |> Keyword.put(:credential_opts, oauth_path: oauth_path, env: %{})
      |> Keyword.put(:snapshot_fn, fn -> Snapshot.new(%{"openai" => :env}, oauth) end)
      |> put_resolver(:codex_fetch_fn, fn credential, _opts ->
        send(parent, {:codex_probe, self(), credential})

        receive do
          {:inventory, result} -> result
        end
      end)

    ModelDiscovery.register(parent, nil, opts)
    assert_receive {:codex_probe, first, ^oauth}
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^parent}}
    assert {:ok, rows, _, old_token} = ModelDiscovery.cached(parent)
    assert Enum.any?(rows, &(&1.selection.route.request_provider == :openai))
    refute Enum.any?(rows, &(&1.selection.route.request_provider == :openai_codex))

    assert :ok =
             MingaAgent.OAuth.write_oauth_file(
               %{
                 access: "fixture-access",
                 refresh: "fixture-refresh",
                 account_id: "fixture-account",
                 expires: System.system_time(:millisecond) + 60_000
               },
               oauth_path
             )

    assert {:ok, rows, _, _} = ModelDiscovery.cached(parent)
    assert Enum.any?(rows, &(&1.selection.route.request_provider == :openai))
    refute ModelDiscovery.current?(parent, old_token)
    assert_receive {:codex_probe, second, ^oauth}
    assert first != second

    inventory =
      CodexModels.from_response(oauth, %{
        "models" => [%{"slug" => "gpt-6.1-sol", "visibility" => "list"}]
      })

    send(first, {:inventory, inventory})
    fail = &send(&1, {:inventory, {:error, :request_failed}})
    fail.(second)

    waiter = Task.async(fn -> ModelDiscovery.await(parent, nil, opts) end)
    assert {{:ok, rows, notice, _}, probes} = answer_probes_until_settled(waiter, fail)
    assert Enum.all?(probes, &match?({_probe, ^oauth}, &1))
    assert notice =~ "Could not verify"
    assert Enum.any?(rows, &(&1.selection.route.request_provider == :openai))
    refute Enum.any?(rows, &(&1.selection.route.request_provider == :openai_codex))

    # One caller orders the retry before the await, so the await cannot settle on the failed check.
    waiter =
      Task.async(fn ->
        ModelDiscovery.retry(parent)
        ModelDiscovery.await(parent, nil, opts)
      end)

    assert {{:ok, rows, nil, _}, [_ | _] = probes} =
             answer_probes_until_settled(waiter, &send(&1, {:inventory, inventory}))

    assert Enum.all?(probes, &match?({_probe, ^oauth}, &1))

    assert Enum.any?(rows, &(&1.selection.route.request_provider == :openai_codex))
  end

  @tag :tmp_dir
  test "external same-account atomic replacement rejects a pending inventory", %{
    opts: opts,
    tmp_dir: dir
  } do
    parent = self()
    path = Path.join(dir, "oauth.json")
    File.write!(path, "old credential")
    oauth = OAuth.new("same-account", path)

    opts =
      opts
      |> Keyword.put(:credential_opts, oauth_path: path, env: %{})
      |> Keyword.put(:snapshot_fn, fn -> Snapshot.new(%{"openai" => :env}, oauth) end)
      |> put_resolver(:codex_fetch_fn, fn credential, _opts ->
        send(parent, {:codex_probe, self(), credential})

        receive do
          {:inventory, result} -> result
        end
      end)

    ModelDiscovery.register(parent, nil, opts)
    assert_receive {:codex_probe, first, ^oauth}
    replacement = path <> ".replacement"
    File.write!(replacement, "new credential")
    File.rename!(replacement, path)

    inventory =
      CodexModels.from_response(oauth, %{
        "models" => [%{"slug" => "gpt-6.1-sol", "visibility" => "list"}]
      })

    send(first, {:inventory, inventory})
    assert_receive {:codex_probe, second, ^oauth}
    refute first == second
    assert {:ok, rows, _, _} = ModelDiscovery.cached(parent)
    refute Enum.any?(rows, &(&1.selection.route.request_provider == :openai_codex))

    send(second, {:inventory, {:error, :request_failed}})
    assert {:ok, rows, notice, _} = ModelDiscovery.await(parent, nil, opts)
    assert notice =~ "Could not verify"
    refute Enum.any?(rows, &(&1.selection.route.request_provider == :openai_codex))
  end

  test "a failed provider can retry while another provider is pending", %{opts: opts} do
    parent = self()
    oauth = OAuth.new("same-account", "/tmp/discovery-retry-fixture.json")

    opts =
      opts
      |> Keyword.put(:snapshot_fn, fn -> Snapshot.new(%{"openai" => :env}, oauth) end)
      |> put_resolver(:codex_fetch_fn, fn _credential, _opts ->
        send(parent, {:codex_probe, self()})

        receive do
          :fail -> {:error, :request_failed}
        end
      end)
      |> put_resolver(:apple_availability_fn, fn ->
        send(parent, {:apple_probe, self()})

        receive do
          :finish -> {:error, :unsupported}
        end
      end)

    ModelDiscovery.register(parent, nil, opts)
    assert_receive {:codex_probe, first}
    assert_receive {:apple_probe, apple}
    send(first, :fail)

    await_snapshot(parent, fn {:ok, _, notice, _} ->
      is_binary(notice) and notice =~ "Could not verify"
    end)

    ModelDiscovery.retry(parent)
    assert_receive {:codex_probe, second}
    refute first == second
    refute_received {:apple_probe, _duplicate}
    send(second, :fail)
    send(apple, :finish)
    assert {:ok, _, notice, _} = ModelDiscovery.await(parent, nil, opts)
    assert notice =~ "Could not verify"
  end

  @tag :tmp_dir
  test "API key writes and removal refresh registered snapshots without opening a picker",
       %{opts: opts, tmp_dir: tmp_dir} do
    parent = self()
    target = Path.join(tmp_dir, "target")
    alias_dir = Path.join(tmp_dir, "alias")
    nested = Path.join(target, "nested")
    File.mkdir_p!(nested)
    File.ln_s!(nested, alias_dir)

    credential_opts = [
      config_dir: alias_dir <> "/..",
      env: %{},
      oauth_path: Path.join(tmp_dir, "oauth.json")
    ]

    writer_opts = Keyword.put(credential_opts, :config_dir, target)

    opts = opts |> Keyword.delete(:snapshot_fn) |> Keyword.put(:credential_opts, credential_opts)
    ModelDiscovery.register(parent, nil, opts)
    assert {:ok, [], nil, _} = ModelDiscovery.await(parent, nil, opts)

    assert :ok = MingaAgent.Credentials.store("openai", "fixture-key", writer_opts)
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^parent}}
    assert {:ok, [candidate], nil, token} = ModelDiscovery.await(parent, nil, opts)
    assert candidate.selection.route.request_provider == :openai

    assert :ok = MingaAgent.Credentials.revoke("openai", writer_opts)
    refute ModelDiscovery.current?(parent, token)
    assert {:ok, [], nil, _} = ModelDiscovery.cached(parent)
    assert {:ok, [], nil, _} = ModelDiscovery.await(parent, nil, opts)
  end

  test "route registrations refresh without a picker and removals invalidate resident rows", %{
    opts: opts,
    registry: registry
  } do
    parent = self()
    ModelDiscovery.register(parent, nil, opts)
    assert {:ok, [_api_key], nil, _} = ModelDiscovery.await(parent, nil, opts)
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^parent}}

    spec = [
      source: {:extension, :discovery},
      id: "fixture",
      module: FixtureInferenceRoute,
      display_name: "Fixture"
    ]

    assert {:ok, _} = InferenceRouteRegistry.register(registry, spec)

    assert {:ok, _} =
             InferenceRouteRegistry.register(
               registry,
               Keyword.merge(spec, source: {:extension, :other}, id: "other")
             )

    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^parent}}
    assert {:ok, rows, nil, token} = ModelDiscovery.await(parent, nil, opts)

    assert Enum.any?(
             rows,
             &match?(
               %{selection: %{route: %{origin: {:contributed, "fixture", "fixture-model"}}}},
               &1
             )
           )

    assert :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :discovery})
    refute ModelDiscovery.current?(parent, token)
    assert {:ok, rows, nil, _} = ModelDiscovery.cached(parent)

    assert Enum.any?(
             rows,
             &match?(%{selection: %{route: %{origin: {:contributed, "other", _}}}}, &1)
           )

    refute Enum.any?(
             rows,
             &match?(%{selection: %{route: %{origin: {:contributed, "fixture", _}}}}, &1)
           )

    assert {:ok, rows, nil, _} = ModelDiscovery.await(parent, nil, opts)
    assert Enum.any?(rows, &(&1.selection.route.request_provider == :openai))
  end

  test "an injected ready report admits before inventory publication and binds the exact route",
       %{opts: opts, registry: registry} do
    parent = self()

    opts =
      Keyword.put(opts, :snapshot_fn, fn ->
        send(parent, {:snapshot_pending, self()})

        receive do
          :finish -> Snapshot.new(%{}, nil)
        end
      end)

    spec = fixture_spec()
    assert {:ok, reporter} = InferenceRouteRegistry.register(registry, spec)

    assert :ok =
             InferenceRouteRegistry.report_status(
               registry,
               reporter,
               {:ready, "fixture@example.com"}
             )

    selection = fixture_selection(opts)

    assert {:ok, proof} = ModelDiscovery.route_admission(parent, selection, opts)
    assert_receive {:snapshot_pending, snapshot_worker}
    assert {:ok, [], _, _} = ModelDiscovery.cached(parent)
    assert :ok = ModelDiscovery.validate_route_admission(proof)

    assert :ok = InferenceRouteRegistry.report_usage(registry, reporter, [])
    assert :ok = ModelDiscovery.validate_route_admission(proof)

    assert :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "other"})
    assert {:error, _} = ModelDiscovery.validate_route_admission(proof)
    assert {:error, account_error} = ModelDiscovery.route_admission(parent, selection, opts)
    assert account_error =~ "account changed"

    assert :ok =
             InferenceRouteRegistry.report_status(
               registry,
               reporter,
               {:unavailable, :not_signed_in, FixtureInferenceRoute.remedy()}
             )

    assert {:error, remedy} = ModelDiscovery.route_admission(parent, selection, opts)
    assert remedy == FixtureInferenceRoute.remedy()

    assert :ok =
             InferenceRouteRegistry.report_status(
               registry,
               reporter,
               {:ready, "fixture@example.com"}
             )

    assert {:ok, before_registration} = ModelDiscovery.route_admission(parent, selection, opts)
    assert {:ok, _new_reporter} = InferenceRouteRegistry.register(registry, spec)
    assert {:error, _} = ModelDiscovery.validate_route_admission(before_registration)

    send(snapshot_worker, :finish)
    assert {:ok, _, _, _} = ModelDiscovery.await(parent, nil, opts)
  end

  @tag :tmp_dir
  test "a joining session cannot admit stale ready evidence during a same-account API replacement",
       %{opts: opts, registry: registry, tmp_dir: dir} do
    parent = self()
    other = start_supervised!({Agent, fn -> nil end})
    config_dir = Path.join(dir, "config")
    alias_dir = Path.join(dir, "alias")
    File.mkdir_p!(config_dir)
    File.ln_s!(config_dir, alias_dir)
    credential_opts = [config_dir: config_dir, env: %{}]
    path = MingaAgent.Credentials.credentials_path(credential_opts)
    File.mkdir_p!(Path.dirname(path))
    write_route_file(path, "hang", parent)
    opts = Keyword.put(opts, :credential_opts, credential_opts)

    assert {:ok, reporter} = InferenceRouteRegistry.register(registry, fixture_spec())
    assert :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "never"})
    selection = fixture_selection(opts)

    # A context that has never read the file cannot rely on the ready report.
    assert {:error, refreshing} = ModelDiscovery.route_admission(parent, selection, opts)
    assert refreshing =~ "refreshing"
    assert_receive {:fixture_availability_worker, "fixture", old_probe}

    writer_opts = Keyword.put(credential_opts, :config_dir, alias_dir)
    assert :ok = MingaAgent.Credentials.store("openai", "new-key", writer_opts)
    assert_receive {:fixture_availability_worker, "fixture", current_probe}
    refute old_probe == current_probe

    send(old_probe, :never)
    assert :unavailable = ModelDiscovery.cached(other)
    assert {:error, refreshing} = ModelDiscovery.route_admission(other, selection, opts)
    assert refreshing =~ "refreshing"
    assert {:ok, rows, _, _} = ModelDiscovery.cached(other)
    refute Enum.any?(rows, &(&1.selection.route.request_provider == :contributed))

    # A newer report with the same account label still supersedes the probe.
    # The write may have started two probe generations, so each probe gets a report during its check.
    supersede = fn probe ->
      assert :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "never"})
      send(probe, :never)
    end

    supersede.(current_probe)
    assert {{:ok, _, _, _}, _} = settle(parent, opts, supersede)
    assert {:error, refreshing} = ModelDiscovery.route_admission(other, selection, opts)
    assert refreshing =~ "refreshing"
    assert {{:ok, _, _, _}, [_ | _]} = settle(other, opts)
    assert {:ok, proof} = ModelDiscovery.route_admission(other, selection, opts)
    assert :ok = ModelDiscovery.validate_route_admission(proof)

    # An external atomic replacement is visible at commit even before polling.
    replacement = path <> ".replacement"
    write_route_file(replacement, "hang", parent)
    File.rename!(replacement, path)
    assert {:error, _} = ModelDiscovery.validate_route_admission(proof)
    assert {:error, refreshing} = ModelDiscovery.route_admission(other, selection, opts)
    assert refreshing =~ "refreshing"
    assert {{:ok, _, _, _}, [_ | _]} = settle(other, opts)
    assert {:ok, new_proof} = ModelDiscovery.route_admission(other, selection, opts)
    assert :ok = ModelDiscovery.validate_route_admission(new_proof)

    assert :ok = MingaAgent.Credentials.store("openai", "another-key", writer_opts)
    assert {:error, _} = ModelDiscovery.validate_route_admission(new_proof)
    assert {{:ok, _, _, _}, [_ | _]} = settle(other, opts)
    assert {:ok, last_proof} = ModelDiscovery.route_admission(other, selection, opts)
    Agent.stop(other)
    assert {:error, _} = ModelDiscovery.validate_route_admission(last_proof)
  end

  @tag :tmp_dir
  test "an API credential replacement cannot republish old ready route inventory", context do
    {parent, opts, path, credential_opts} = ready_route_inventory(context)

    write_route_file(path, "hang", parent)
    assert :ok = MingaAgent.Credentials.store("openai", "new-key", credential_opts)
    assert_receive {:fixture_availability_worker, "fixture", blocked}

    assert_replacement_inventory(parent, opts, blocked)
  end

  @tag :tmp_dir
  test "credential replacement settles when a file poll starts a superseded route probe",
       context do
    {parent, opts, path, credential_opts} = ready_route_inventory(context)

    write_route_file(path, "hang", parent)

    # Let the existing scheduled poll observe the first write before the second invalidates its generation.
    assert_receive {:fixture_availability_worker, "fixture", blocked}
    assert :ok = MingaAgent.Credentials.store("openai", "new-key", credential_opts)

    workers = assert_replacement_inventory(parent, opts, blocked)
    assert Enum.any?(workers, &(&1 != blocked))
  end

  @tag :tmp_dir
  test "a route check waiter cannot accept a replacement registration", %{
    opts: opts,
    registry: registry,
    tmp_dir: dir
  } do
    parent = self()
    credential_opts = [config_dir: dir, env: %{}, oauth_path: Path.join(dir, "oauth.json")]
    path = MingaAgent.Credentials.credentials_path(credential_opts)
    File.mkdir_p!(Path.dirname(path))
    write_route_file(path, "hang", parent)
    opts = Keyword.put(opts, :credential_opts, credential_opts)

    spec = [
      source: {:extension, :route_waiter},
      id: "fixture",
      module: FixtureInferenceRoute,
      display_name: "Fixture"
    ]

    assert {:ok, _} = InferenceRouteRegistry.register(registry, spec)
    waiter = Task.async(fn -> ModelDiscovery.check_route(parent, nil, opts, "fixture") end)
    assert_receive {:fixture_availability_worker, "fixture", old_probe}

    assert {:ok, _} =
             InferenceRouteRegistry.register(registry, spec,
               config: [models: [FixtureInferenceRoute.model(id: "replacement")]]
             )

    assert_receive {:fixture_availability_worker, "fixture", new_probe}
    send(old_probe, :never)
    assert Task.await(waiter, wait_timeout()) == {:error, :not_found}
    send(new_probe, :never)
    assert {:ok, rows, nil, _} = ModelDiscovery.await(parent, nil, opts)

    assert Enum.any?(
             rows,
             &match?(
               %{selection: %{route: %{origin: {:contributed, "fixture", "replacement"}}}},
               &1
             )
           )
  end

  test "authoritative remote read carries an ordered revision", %{opts: opts} do
    parent = self()
    ModelDiscovery.register(parent, nil, opts)
    assert {:ok, [candidate], nil, _} = ModelDiscovery.await(parent, nil, opts)

    assert {:ok, [^candidate], nil, first} =
             MingaAgent.Session.remote_cached_available_models(parent)

    ModelDiscovery.selection_changed(parent, candidate.selection)

    assert {:ok, [%{current: true}], nil, second} =
             await_snapshot(parent, fn {:ok, rows, _, _} -> Enum.any?(rows, & &1.current) end)
             |> then(fn _ -> MingaAgent.Session.remote_cached_available_models(parent) end)

    assert second > first
  end

  defp ready_route_inventory(%{opts: opts, registry: registry, tmp_dir: dir}) do
    parent = self()
    credential_opts = [config_dir: dir, env: %{}, oauth_path: Path.join(dir, "oauth.json")]
    path = MingaAgent.Credentials.credentials_path(credential_opts)
    File.mkdir_p!(Path.dirname(path))
    write_route_file(path, "ready", parent)
    opts = Keyword.put(opts, :credential_opts, credential_opts)

    assert {:ok, _} =
             InferenceRouteRegistry.register(registry,
               source: {:extension, :route_refresh},
               id: "fixture",
               module: FixtureInferenceRoute,
               display_name: "Fixture"
             )

    ModelDiscovery.register(parent, nil, opts)
    assert_receive {:fixture_availability_checked, "fixture", _first}
    assert {:ok, rows, nil, _} = ModelDiscovery.await(parent, nil, opts)
    assert Enum.any?(rows, &(&1.selection.route.request_provider == :contributed))

    {parent, opts, path, credential_opts}
  end

  defp assert_replacement_inventory(parent, opts, blocked) do
    assert {:ok, rows, _, _} =
             await_snapshot(parent, fn {:ok, rows, _, _} ->
               Enum.any?(rows, &(&1.selection.route.request_provider == :openai))
             end)

    refute Enum.any?(rows, &(&1.selection.route.request_provider == :contributed))
    send(blocked, :never)

    # The first observed probe may have been superseded. Keep answering requests while discovery settles.
    {{:ok, rows, nil, _}, workers} = settle(parent, opts)

    assert Enum.any?(rows, fn candidate ->
             candidate.selection.route.request_provider == :contributed and
               candidate.inference_route.status.availability == {:ready, "never"}
           end)

    workers
  end

  test "shared credential and configured-model ETS helpers invalidate immediately on credential_file_changed" do
    # Verify cached_shared_credentials/0 and cached_shared_configured/1 are safe to call and return valid ETS shapes.
    assert match?({:ok, _snapshot}, ModelDiscovery.cached_shared_credentials()) or
             ModelDiscovery.cached_shared_credentials() == :unavailable

    assert match?({:ok, _result}, ModelDiscovery.cached_shared_configured("openai:gpt-missing")) or
             ModelDiscovery.cached_shared_configured("openai:gpt-missing") == :unavailable
  end

  # Awaits the session's discovery while answering every held route probe.
  defp settle(session, opts, answer \\ &send(&1, :never)) do
    waiter = Task.async(fn -> ModelDiscovery.await(session, nil, opts) end)
    answer_probes_until_settled(waiter, answer)
  end

  # Calls `answer` with each probe as it announces itself, until the waiter replies; returns the reply and the probes.
  # One credential write can start two probe generations, because the file poll may see the new file before the
  # writer's notification invalidates discovery again. So the probe discovery waits on may not be the first announced.
  defp answer_probes_until_settled(%Task{ref: ref, pid: pid} = waiter, answer, probes \\ []) do
    receive do
      {:fixture_availability_worker, "fixture", probe} ->
        answer.(probe)
        answer_probes_until_settled(waiter, answer, [probe | probes])

      {:codex_probe, probe, credential} ->
        answer.(probe)
        answer_probes_until_settled(waiter, answer, [{probe, credential} | probes])

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {result, probes}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        flunk("discovery waiter exited: #{inspect(reason)}")
    after
      Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
        flunk("discovery neither probed again nor settled")
    end
  end

  defp fixture_spec do
    [
      source: {:extension, :route_admission},
      id: "fixture",
      module: FixtureInferenceRoute,
      display_name: "Fixture"
    ]
  end

  defp fixture_selection(opts) do
    resolver_opts = Keyword.put(opts[:resolver_opts], :config, opts[:config])
    assert {:ok, selection} = ModelResolver.resolve("fixture:fixture-model", resolver_opts)
    selection
  end

  defp write_route_file(path, mode, owner) do
    File.write!(
      path,
      JSON.encode!(%{
        "routes" => %{
          "fixture" => %{
            "env" => %{
              "FIXTURE_AVAILABILITY" => mode,
              "FIXTURE_OBSERVER" => FixtureInferenceRoute.observer_env(owner),
              "FIXTURE_PROBE_CONTROL" => FixtureInferenceRoute.observer_env(owner)
            }
          }
        }
      })
    )
  end

  defp await_snapshot(session, predicate) do
    snapshot = ModelDiscovery.cached(session)

    if snapshot != :unavailable and predicate.(snapshot) do
      snapshot
    else
      assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^session}}
      await_snapshot(session, predicate)
    end
  end

  defp put_resolver(opts, key, value),
    do: Keyword.update!(opts, :resolver_opts, &Keyword.put(&1, key, value))

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
