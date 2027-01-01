defmodule MingaAgent.InferenceRouteRegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias Minga.Extension.ModelRoutes
  alias Minga.Test.Call
  alias MingaAgent.InferenceRoute.{PlanWindow, Reporter, Status, StatusChangedEvent}
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRouteRegistry.Entry
  alias MingaAgent.Test.FixtureInferenceRoute
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.UsageLimit

  setup do
    name = :"inference_route_registry_#{System.unique_integer([:positive])}"
    start_supervised!({InferenceRouteRegistry, name: name})
    %{registry: name}
  end

  test "missing selections and removed contributed routes do not change catalog usage limits",
       %{registry: registry} do
    selection =
      ModelSelectionFixture.selection(request_provider: :openai_codex)

    limit = UsageLimit.unknown("ChatGPT")
    :ok = InferenceRouteRegistry.usage_limit_observed(registry, selection, limit)
    limits = InferenceRouteRegistry.usage_limits(registry)

    {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))

    contributed =
      ModelSelectionFixture.selection(
        request_provider: :contributed,
        origin: {:contributed, "fixture", "fixture-model"},
        route_id: "fixture/fixture-model",
        model_id: "fixture-model",
        model_provider: "fixture"
      )

    :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})
    revision = InferenceRouteRegistry.discovery_revision(registry)
    before = InferenceRouteRegistry.revision_value(revision)

    for selection <- [nil, contributed] do
      assert :ok = InferenceRouteRegistry.usage_limit_observed(registry, selection, limit)
      assert :ok = InferenceRouteRegistry.usage_limit_lifted(registry, selection)
    end

    assert InferenceRouteRegistry.revision_value(revision) == before
    assert InferenceRouteRegistry.usage_limits(registry) == limits
  end

  defp spec(source, id \\ "fixture"),
    do: [source: source, id: id, module: FixtureInferenceRoute, display_name: "Fixture Route"]

  test "registers a route with its models and an unknown status", %{registry: registry} do
    assert {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))

    assert {:ok, %Entry{spec: spec, models: [model], status: status}} =
             InferenceRouteRegistry.lookup(registry, "fixture")

    assert spec.source == {:extension, :one}
    assert model.id == "fixture-model"
    assert status == Status.unknown()
    assert [%Entry{}] = InferenceRouteRegistry.list(registry)
  end

  test "a second source cannot take a route id and the first route keeps working",
       %{registry: registry} do
    {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))

    assert {:error, {:duplicate_route_id, "fixture", {:extension, :one}, {:extension, :two}}} =
             InferenceRouteRegistry.register(registry, spec({:extension, :two}))

    assert {:ok, %Entry{spec: %{source: {:extension, :one}}}} =
             InferenceRouteRegistry.lookup(registry, "fixture")
  end

  test "the owning source can replace its route, which retires the old reporter",
       %{registry: registry} do
    {:ok, old} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
    :ok = InferenceRouteRegistry.report_status(registry, old, {:ready, "a"})
    replacement = FixtureInferenceRoute.model(id: "other-model")

    assert {:ok, new} =
             InferenceRouteRegistry.register(registry, spec({:extension, :one}),
               config: [models: [replacement]]
             )

    assert {:ok, %Entry{models: [%{id: "other-model"}], status: status}} =
             InferenceRouteRegistry.lookup(registry, "fixture")

    assert status == Status.unknown()

    assert {:error, :stale_reporter} =
             InferenceRouteRegistry.report_status(registry, old, {:ready, "a"})

    assert :ok = InferenceRouteRegistry.report_status(registry, new, {:ready, "b"})
  end

  test "rejects invalid specs, modules that miss callbacks, and invalid model lists",
       %{registry: registry} do
    assert {:error, {:invalid_spec, :reserved_id}} =
             InferenceRouteRegistry.register(registry, spec({:extension, :one}, "anthropic"))

    assert {:error, {:invalid_route_module, Enum}} =
             InferenceRouteRegistry.register(
               registry,
               Keyword.put(spec({:extension, :one}), :module, Enum)
             )

    model = FixtureInferenceRoute.model()

    for {models, reason} <- [
          {[], {:expected_non_empty_list, []}},
          {[model, model], :duplicate_model_id},
          {[%{id: "map"}], {:invalid_model_field, :struct}}
        ] do
      assert {:error, {:invalid_models, ^reason}} =
               InferenceRouteRegistry.register(registry, spec({:extension, :one}),
                 config: [models: models]
               )
    end

    assert InferenceRouteRegistry.list(registry) == []
  end

  test "a reporter works from any process and is rejected once its route is removed",
       %{registry: registry} do
    {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
    remedy = "Not signed in. Run: login"
    parent = self()

    spawn(fn ->
      send(
        parent,
        {:reported,
         InferenceRouteRegistry.report_status(
           registry,
           reporter,
           {:unavailable, :not_signed_in, remedy}
         )}
      )
    end)

    assert_receive {:reported, :ok}

    assert {:ok, %Entry{status: %Status{availability: {:unavailable, :not_signed_in, ^remedy}}}} =
             InferenceRouteRegistry.lookup(registry, "fixture")

    assert {:error, :invalid_status} =
             InferenceRouteRegistry.report_status(registry, reporter, :ready)

    forged = %{reporter | token: make_ref()}

    assert {:error, :stale_reporter} =
             InferenceRouteRegistry.report_status(registry, forged, {:ready, "x"})

    :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})

    assert {:error, :unknown_route} =
             InferenceRouteRegistry.report_status(registry, reporter, {:ready, "x"})
  end

  test "refresh records ready, unavailable, failing, and slow routes without blocking",
       %{registry: registry} do
    for id <- ~w(ready offline raises hangs invalid badcred) do
      {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}, id))
    end

    modes = %{"raises" => "raise", "hangs" => "hang", "invalid" => "invalid"}

    credential_fn = fn
      "badcred" ->
        {:error, "Fix routes.badcred.env in credentials.json."}

      route_id ->
        {:ok, %{env: %{"FIXTURE_AVAILABILITY" => Map.get(modes, route_id, "ready")}}}
    end

    entries =
      InferenceRouteRegistry.refresh_availability(registry,
        timeout: 200,
        route_credential_fn: credential_fn
      )

    statuses = Map.new(entries, &{&1.spec.id, &1.status.availability})

    assert statuses["ready"] == {:ready, "fixture@example.com"}
    assert statuses["offline"] == {:unavailable, :not_signed_in, FixtureInferenceRoute.remedy()}

    assert statuses["badcred"] ==
             {:unavailable, :invalid_route_credential,
              "Fix routes.badcred.env in credentials.json."}

    for id <- ~w(raises hangs invalid) do
      assert {:unavailable, :availability_check_failed, remedy} = statuses[id]
      assert remedy =~ "Could not check Fixture Route"
    end
  end

  test "refresh results do not overwrite a route that was replaced meanwhile",
       %{registry: registry} do
    {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
    [entry] = InferenceRouteRegistry.list(registry)
    :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})

    assert :discarded =
             Call.call(
               registry,
               {:refreshed, "fixture", entry.registration, entry.availability_version,
                Status.unknown(), {:error, :kept}, nil}
             )

    assert InferenceRouteRegistry.list(registry) == []
  end

  test "source cleanup removes only that source's routes", %{registry: registry} do
    {:ok, _reporter} =
      InferenceRouteRegistry.register(registry, spec({:extension, :one}, "first"))

    {:ok, _reporter} =
      InferenceRouteRegistry.register(registry, spec({:extension, :two}, "second"))

    callbacks = %{
      inference_routes: &InferenceRouteRegistry.unregister_source(registry, &1)
    }

    assert :ok =
             ContributionCleanup.finalize_source({:extension, :one}, :inference_routes,
               callbacks: callbacks
             )

    assert [%Entry{spec: %{id: "second"}}] = InferenceRouteRegistry.list(registry)
  end

  test "the application registry participates in source cleanup" do
    assert Map.has_key?(ContributionCleanup.merge_callbacks(%{}), :inference_routes)
  end

  test "route errors are classified by the route, with a safe fallback", %{registry: registry} do
    {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))

    assert {:rate_limited, "Fixture route is rate limited."} =
             InferenceRouteRegistry.classify_error(registry, "fixture", :rate_limited)

    assert {:provider_error, "The fixture route failed."} =
             InferenceRouteRegistry.classify_error(registry, "fixture", :anything)

    assert {:unreachable, message} =
             InferenceRouteRegistry.classify_error(registry, "missing", :anything)

    assert message =~ "no extension provides it"
  end

  describe "plan usage, status events, and model refresh" do
    setup do
      events = :"route_events_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      name = :"route_registry_events_#{System.unique_integer([:positive])}"
      start_supervised!({InferenceRouteRegistry, name: name, events: events}, id: name)
      :ok = Minga.Events.subscribe(:inference_route_status_changed, registry: events)
      %{registry: name}
    end

    defp window(attrs) do
      Keyword.merge(
        [kind: "five_hour", utilization: 0.82, resets_at: nil, status: :warning],
        attrs
      )
    end

    test "usage is reported from any process, kept apart from availability, and published",
         %{registry: registry} do
      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      parent = self()

      spawn(fn ->
        send(
          parent,
          {:reported, InferenceRouteRegistry.report_usage(registry, reporter, [window([])])}
        )
      end)

      assert_receive {:reported, :ok}

      assert_receive {:minga_event, :inference_route_status_changed,
                      %StatusChangedEvent{
                        route_id: "fixture",
                        short_name: "Fixture Route",
                        status: %Status{plan_usage: [usage]}
                      }}

      assert %PlanWindow{kind: "five_hour", utilization: 0.82, status: :warning} = usage

      :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "me"})

      assert {:ok, %Entry{status: %Status{availability: {:ready, "me"}, plan_usage: [^usage]}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      InferenceRouteRegistry.refresh_availability(registry)

      assert {:ok, %Entry{status: %Status{plan_usage: [^usage]}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")
    end

    test "a first report without data is published once; unchanged and invalid reports publish nothing",
         %{registry: registry} do
      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))

      assert {:ok, %Entry{status: %Status{plan_usage: :unreported}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      # The first report ends "checking", even without data, so subscribers must hear it.
      assert :ok = InferenceRouteRegistry.report_usage(registry, reporter, [])

      assert_receive {:minga_event, :inference_route_status_changed,
                      %StatusChangedEvent{status: %Status{plan_usage: nil}}}

      assert :ok = InferenceRouteRegistry.report_usage(registry, reporter, [])
      refute_receive {:minga_event, :inference_route_status_changed, _event}, 50

      assert {:ok, %Entry{status: %Status{plan_usage: nil}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      for {field, value} <- [
            utilization: 1.2,
            utilization: -0.1,
            status: :blocked,
            kind: "",
            resets_at: "soon"
          ] do
        assert {:error, {:invalid_plan_window, ^field}} =
                 InferenceRouteRegistry.report_usage(registry, reporter, [
                   window([{field, value}])
                 ])
      end

      :ok = InferenceRouteRegistry.report_usage(registry, reporter, [window([])])
      assert_receive {:minga_event, :inference_route_status_changed, _event}
      :ok = InferenceRouteRegistry.report_usage(registry, reporter, [window([])])
      refute_receive {:minga_event, :inference_route_status_changed, _event}, 50

      :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})

      assert {:error, :unknown_route} =
               InferenceRouteRegistry.report_usage(registry, reporter, [window([])])
    end

    test "source cleanup publishes unavailable status without usage for each removed route",
         %{registry: registry} do
      source = {:extension, :one}

      for {id, owner} <- [{"first", source}, {"second", source}, {"other", {:extension, :two}}] do
        {:ok, reporter} = InferenceRouteRegistry.register(registry, spec(owner, id))
        :ok = InferenceRouteRegistry.report_usage(registry, reporter, [window([])])

        assert_receive {:minga_event, :inference_route_status_changed,
                        %StatusChangedEvent{route_id: ^id}}
      end

      callbacks = %{inference_routes: &InferenceRouteRegistry.unregister_source(registry, &1)}

      assert :ok =
               ContributionCleanup.finalize_source(source, :inference_routes,
                 callbacks: callbacks
               )

      for id <- ["first", "second"] do
        assert_receive {:minga_event, :inference_route_status_changed,
                        %StatusChangedEvent{
                          route_id: ^id,
                          status: %Status{availability: {:unavailable, :unregistered, _}} = status
                        }}

        assert Status.plan_windows(status) == nil
        assert {:error, :not_found} = InferenceRouteRegistry.lookup(registry, id)
      end

      assert [%Entry{spec: %{id: "other"}, status: %Status{plan_usage: [_]}}] =
               InferenceRouteRegistry.list(registry)

      assert :ok = InferenceRouteRegistry.unregister_source(registry, source)
      refute_receive {:minga_event, :inference_route_status_changed, _event}, 50
    end

    test "refreshing a route lists its models again in the check worker", %{registry: registry} do
      {:ok, models} = Agent.start_link(fn -> [FixtureInferenceRoute.model(id: "old")] end)

      {:ok, _reporter} =
        InferenceRouteRegistry.register(registry, spec({:extension, :one}),
          config: [models_agent: models]
        )

      Agent.update(models, fn _old -> [FixtureInferenceRoute.model(id: "new")] end)
      InferenceRouteRegistry.refresh_availability(registry)

      assert {:ok, %Entry{models: [%{id: "new"}]}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      Agent.update(models, fn _new -> [] end)
      InferenceRouteRegistry.refresh_availability(registry)

      assert {:ok, %Entry{models: [%{id: "new"}]}} =
               InferenceRouteRegistry.lookup(registry, "fixture")
    end

    test "a slow model listing keeps the previous models and never changes availability",
         %{registry: registry} do
      {:ok, models} = Agent.start_link(fn -> [FixtureInferenceRoute.model(id: "kept")] end)

      {:ok, _reporter} =
        InferenceRouteRegistry.register(registry, spec({:extension, :one}),
          config: [models_agent: models]
        )

      Agent.update(models, fn _models -> :block end)
      InferenceRouteRegistry.refresh_availability(registry, timeout: 1_000, models_timeout: 100)

      assert {:ok,
              %Entry{
                models: [%{id: "kept"}],
                status: %Status{availability: {:ready, "fixture@example.com"}}
              }} = InferenceRouteRegistry.lookup(registry, "fixture")
    end

    test "a refresh started before a re-register is discarded, even for the same spec",
         %{registry: registry} do
      {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      {:ok, old} = InferenceRouteRegistry.lookup(registry, "fixture")

      {:ok, _reporter} =
        InferenceRouteRegistry.register(registry, spec({:extension, :one}),
          config: [models: [FixtureInferenceRoute.model(id: "fresh")]]
        )

      {:ok, unavailable} = Status.new({:unavailable, :stale, "Stale check."})

      assert :discarded =
               Call.call(
                 registry,
                 {:refreshed, "fixture", old.registration, old.availability_version, unavailable,
                  {:ok, [FixtureInferenceRoute.model(id: "stale")]}, nil}
               )

      assert {:ok, %Entry{models: [%{id: "fresh"}], status: %Status{availability: :unknown}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")
    end

    test "a refresh that finishes after a newer report keeps the newer availability",
         %{registry: registry} do
      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      {:ok, before_report} = InferenceRouteRegistry.lookup(registry, "fixture")

      :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "newer"})
      {:ok, unavailable} = Status.new({:unavailable, :stale, "Stale check."})

      assert :discarded =
               Call.call(
                 registry,
                 {:refreshed, "fixture", before_report.registration,
                  before_report.availability_version, unavailable,
                  {:ok, [FixtureInferenceRoute.model(id: "listed")]}, nil}
               )

      assert {:ok,
              %Entry{models: [%{id: "listed"}], status: %Status{availability: {:ready, "newer"}}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")
    end

    test "only installed availability returns evidence, and usage does not replace its guard",
         %{registry: registry} do
      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      generation = :atomics.new(1, [])

      assert [{:accepted, %{status: %Status{availability: {:ready, account}}}, guard}] =
               InferenceRouteRegistry.refresh_availability_results(registry, [])

      assert {:ok, _, ^guard} = InferenceRouteRegistry.lookup_guarded(registry, "fixture")
      assert :ok = InferenceRouteRegistry.report_usage(registry, reporter, [])
      assert {:ok, _, ^guard} = InferenceRouteRegistry.lookup_guarded(registry, "fixture")

      assert [:discarded] =
               InferenceRouteRegistry.refresh_availability_results(registry,
                 generation: {generation, 1, 1}
               )

      assert {:ok, _, ^guard} = InferenceRouteRegistry.lookup_guarded(registry, "fixture")
      assert :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, account})
      assert {:ok, _, ^guard} = InferenceRouteRegistry.lookup_guarded(registry, "fixture")

      assert :ok =
               InferenceRouteRegistry.report_status(
                 registry,
                 reporter,
                 {:unavailable, :offline, "Offline."}
               )

      assert :atomics.get(guard, 1) == 0
      assert {:ok, _, changed_guard} = InferenceRouteRegistry.lookup_guarded(registry, "fixture")
      assert changed_guard != guard
    end

    test "a refresh can be limited to one route", %{registry: registry} do
      for id <- ~w(first second) do
        {:ok, _reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}, id))
      end

      InferenceRouteRegistry.refresh_availability(registry, route_ids: ["second"])

      statuses =
        Map.new(InferenceRouteRegistry.list(registry), &{&1.spec.id, &1.status.availability})

      assert statuses == %{"first" => :unknown, "second" => {:ready, "fixture@example.com"}}
    end
  end

  describe "Minga.Extension.ModelRoutes" do
    test "registers under the calling extension's invocation source and returns a reporter",
         %{registry: registry} do
      attrs = [id: "fixture", module: FixtureInferenceRoute, display_name: "Fixture Route"]

      assert {:error, :no_extension_context} = ModelRoutes.register(attrs, registry: registry)

      assert {:ok, %Reporter{} = reporter} =
               InvocationContext.with_source({:extension, :bridge}, fn ->
                 ModelRoutes.register(Keyword.put(attrs, :source, {:extension, :spoofed}),
                   registry: registry
                 )
               end)

      assert {:ok, %Entry{spec: %{source: {:extension, :bridge}}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      assert :ok = ModelRoutes.report_status(reporter, {:ready, "me"}, registry: registry)

      assert :ok =
               ModelRoutes.report_usage(
                 reporter,
                 [%{kind: "seven_day", utilization: 0.4, resets_at: nil, status: :allowed}],
                 registry: registry
               )

      setup = [
        id: "with_setup",
        module: FixtureInferenceRoute,
        display_name: "Setup Route",
        setup_action: [label: "Use Setup Route", description: "Sign in with its CLI."]
      ]

      assert {:ok, _setup_reporter} =
               InvocationContext.with_source({:extension, :bridge}, fn ->
                 ModelRoutes.register(setup, registry: registry)
               end)

      assert {:ok, %Entry{spec: %{setup_action: %{label: "Use Setup Route"}}}} =
               InferenceRouteRegistry.lookup(registry, "with_setup")

      assert {:ok, %Entry{spec: %{stall_handling: :host}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")

      assert {:ok, _self_managed_reporter} =
               InvocationContext.with_source({:extension, :bridge}, fn ->
                 ModelRoutes.register(
                   [
                     id: "self_managed",
                     module: FixtureInferenceRoute,
                     display_name: "Self Managed Route",
                     stall_handling: :route
                   ],
                   registry: registry
                 )
               end)

      assert {:ok, %Entry{spec: %{stall_handling: :route}}} =
               InferenceRouteRegistry.lookup(registry, "self_managed")

      assert {:ok, _unversioned_bridge} =
               InvocationContext.with_source({:extension, :claude_bridge}, fn ->
                 ModelRoutes.register(
                   [
                     id: "claude_bridge_unversioned",
                     module: FixtureInferenceRoute,
                     display_name: "Claude (subscription)",
                     short_name: "Claude"
                   ],
                   registry: registry
                 )
               end)

      assert {:ok, %Entry{spec: %{stall_handling: :host}}} =
               InferenceRouteRegistry.lookup(registry, "claude_bridge_unversioned")

      assert {:ok, _old_bridge} =
               InvocationContext.with_source({:extension, :claude_bridge}, fn ->
                 InvocationContext.with_extension_version("0.2.1", fn ->
                   ModelRoutes.register(
                     [
                       id: "claude_bridge_021",
                       module: FixtureInferenceRoute,
                       display_name: "Claude (subscription)",
                       short_name: "Claude"
                     ],
                     registry: registry
                   )
                 end)
               end)

      assert {:ok, %Entry{spec: %{stall_handling: :host}}} =
               InferenceRouteRegistry.lookup(registry, "claude_bridge_021")

      assert {:ok, _bridge_reporter} =
               InvocationContext.with_source({:extension, :claude_bridge}, fn ->
                 InvocationContext.with_extension_version("0.2.2", fn ->
                   ModelRoutes.register(
                     [
                       id: "claude_bridge",
                       module: FixtureInferenceRoute,
                       display_name: "Claude (subscription)",
                       short_name: "Claude",
                       setup_action: %{
                         label: "Use Claude subscription (Claude Code)",
                         description:
                           "Sign in with the Claude Code CLI. Minga never sees your login."
                       }
                     ],
                     registry: registry
                   )
                 end)
               end)

      assert {:ok, %Entry{spec: %{stall_handling: :route}}} =
               InferenceRouteRegistry.lookup(registry, "claude_bridge")

      assert {:ok, %Entry{status: %Status{availability: {:ready, "me"}}}} =
               InferenceRouteRegistry.lookup(registry, "fixture")
    end
  end

  describe "cached_statuses_snapshot/1" do
    test "tracks route registration, status updates, and removal without waiting on a blocked registry",
         %{registry: registry} do
      assert {:ok, %{}} = InferenceRouteRegistry.cached_statuses_snapshot(registry)

      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      {:ok, entry} = InferenceRouteRegistry.lookup(registry, "fixture")

      assert {:ok, %{"fixture" => %Status{availability: :unknown}}} =
               InferenceRouteRegistry.cached_statuses_snapshot(registry)

      :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "me"})

      assert {:ok, %{"fixture" => %Status{availability: {:ready, "me"}}}} =
               InferenceRouteRegistry.cached_statuses_snapshot(registry)

      test_pid = self()

      blocker =
        Task.async(fn ->
          InferenceRouteRegistry.commit_connection(
            registry,
            "fixture",
            entry.registration,
            entry.models,
            {:ready, "me"},
            fn ->
              send(test_pid, {:persist_started, self()})

              receive do
                :release -> :ok
              end
            end
          )
        end)

      assert_receive {:persist_started, registry_pid}

      # Reading cached statuses returns immediately from ETS while commit_connection holds the mailbox.
      assert %{"fixture" => %Status{availability: {:ready, "me"}}} =
               InferenceRouteRegistry.cached_statuses(registry)

      send(registry_pid, :release)
      assert :ok = Task.await(blocker)

      :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})
      assert {:ok, %{}} = InferenceRouteRegistry.cached_statuses_snapshot(registry)
    end

    test "updates ETS :route_statuses before publishing :inference_route_status_changed" do
      events = :"sync_before_publish_events_#{System.unique_integer([:positive])}"
      registry = :"sync_before_publish_routes_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events})
      start_supervised!({InferenceRouteRegistry, name: registry, events: events})

      test_pid = self()

      subscriber =
        start_supervised!(
          {Task,
           fn ->
             Minga.Events.subscribe(:inference_route_status_changed, events)
             send(test_pid, :subscribed)

             for _step <- 1..2 do
               receive do
                 {:minga_event, :inference_route_status_changed, event} ->
                   snapshot = InferenceRouteRegistry.cached_statuses_snapshot(registry)
                   send(test_pid, {:observed_on_event, event.status.availability, snapshot})
               end
             end
           end},
          id: :ets_event_subscriber
        )

      assert_receive :subscribed
      sub_ref = Process.monitor(subscriber)

      {:ok, reporter} = InferenceRouteRegistry.register(registry, spec({:extension, :one}))
      :ok = InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

      assert_receive {:observed_on_event, {:ready, "acct"},
                      {:ok, %{"fixture" => %Status{availability: {:ready, "acct"}}}}}

      :ok = InferenceRouteRegistry.unregister_source(registry, {:extension, :one})

      assert_receive {:observed_on_event, {:unavailable, :unregistered, _msg}, {:ok, %{}}}
      assert_receive {:DOWN, ^sub_ref, :process, ^subscriber, :normal}
    end

    test "syncs ETS :route_entries when install_initial_catalog clears models_pending? with unchanged empty models and unknown status",
         %{registry: registry} do
      defmodule DeferredCatalogRoute do
        @behaviour MingaAgent.InferenceRoute

        @impl true
        @spec models(keyword()) :: [MingaAgent.InferenceRoute.Model.t()]
        def models(config), do: FixtureInferenceRoute.models(config)

        @impl true
        @spec saved_catalog(keyword()) :: {Status.t(), [MingaAgent.InferenceRoute.Model.t()]}
        def saved_catalog(_config), do: {Status.unknown(), []}

        @impl true
        @spec availability(String.t(), MingaAgent.InferenceRoute.route_credential()) ::
                MingaAgent.InferenceRoute.availability()
        def availability(id, cred), do: FixtureInferenceRoute.availability(id, cred)

        @impl true
        @spec stream(MingaAgent.InferenceRoute.Request.t()) ::
                {:ok, MingaAgent.InferenceRoute.Response.t()} | {:error, term()}
        def stream(request), do: FixtureInferenceRoute.stream(request)

        @impl true
        @spec classify_error(term()) :: {MingaAgent.Event.Error.kind(), String.t()}
        def classify_error(reason), do: FixtureInferenceRoute.classify_error(reason)
      end

      {:ok, _reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :deferred_sync},
          id: "deferred-sync",
          module: DeferredCatalogRoute,
          display_name: "Deferred Sync"
        )

      assert {:ok, %Entry{models_pending?: true} = pending} =
               InferenceRouteRegistry.cached_lookup(registry, "deferred-sync")

      assert {:ok, %Entry{models_pending?: false}} =
               InferenceRouteRegistry.install_initial_catalog(
                 registry,
                 pending,
                 {Status.unknown(), []}
               )

      assert {:ok, %Entry{models_pending?: false}} =
               InferenceRouteRegistry.cached_lookup(registry, "deferred-sync")
    end
  end
end
