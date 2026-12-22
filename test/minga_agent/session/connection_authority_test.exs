defmodule MingaAgent.Session.ConnectionAuthorityTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.Event
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaAgent.OAuth.Flow
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture

  @moduletag :tmp_dir

  setup %{tmp_dir: directory} do
    env = Map.new(Credentials.known_providers(), &{Credentials.env_var_for(&1), nil})
    opts = [config_dir: directory, oauth_path: Path.join(directory, "oauth.json"), env: env]
    %{credential_opts: opts, credential_path: Path.join([directory, "minga", "credentials.json"])}
  end

  test "snapshot and change events share one exact target and connection projection", context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    snapshot = Session.editor_snapshot(session)
    assert %ConnectionSnapshot{target: %{session: ^session}} = snapshot.connection
    assert snapshot.connection.target.session_id == Session.session_id(session)
    assert snapshot.connection.credential_readiness == snapshot.credential_readiness
    assert_receive {:agent_event, ^session, {:connection_changed, connection}}
    assert connection == snapshot.connection
    cookie = make_ref()
    kind = {:api_key, "openai"}

    assert {:ok, ref} =
             Session.begin_connection(session, connection.target, kind, self(), {self(), cookie})

    assert next_connection_event(session) ==
             {:connection_changed, %{connection | operation: {:connecting, ref}}}

    assert next_connection_event(session) ==
             {:connection_input_requested, cookie, connection.target, ref, kind}

    assert :ok = Session.cancel_connection(session, connection.target, ref)
    assert_receive {:agent_event, ^session, {:connection_changed, %{operation: :idle}}}
  end

  defp start_gateway_session(context) do
    suffix = System.unique_integer([:positive])
    events = :"connection_gateway_events_#{suffix}"
    start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
    registry = :"connection_gateway_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry, events: events})

    session =
      start_session(context,
        provider: Native,
        events_registry: events,
        provider_opts: [
          mcp_enabled?: false,
          credential_opts: context.credential_opts,
          model_resolver_opts: [
            models: [],
            inference_routes: registry,
            apple_availability_fn: fn -> {:error, :unsupported} end
          ]
        ]
      )

    assert :ok = Session.subscribe(session)
    {session, registry}
  end

  test "gateway setup publishes the verified models even when another request would fail",
       context do
    {session, registry} = start_gateway_session(context)
    target = target(session)
    {:ok, gateway} = ModelGateway.new(:work, base_url: "https://work.example.invalid/v1")
    :ok = ModelGateway.install(registry, [gateway], context.credential_opts)

    {:ok, ref} = Session.begin_connection(session, target, {:gateway_token, gateway}, self())
    :ok = Session.register_connection_worker(session, target, ref, self())

    assert {:ok, %ConnectionSnapshot{operation: :idle}} =
             Session.commit_gateway_token(
               session,
               target,
               ref,
               gateway,
               ["gpt-4o"],
               Secret.new("fixture-work-token")
             )

    assert {:ok, %{models: [%{id: "gpt-4o"}], status: %{availability: {:ready, endpoint}}}} =
             InferenceRouteRegistry.lookup(registry, ModelGateway.route_id(gateway))

    assert endpoint == gateway.base_url
    assert {:ok, candidates, _notice, _validity} = Session.discover_available_models(session)

    assert Enum.any?(
             candidates,
             &(&1.selection.route.provider_label == "work" and
                 &1.selection.route.model_id == "gpt-4o")
           )
  end

  test "gateway setup rejects an obsolete endpoint before admission and again before storage",
       context do
    {session, registry} = start_gateway_session(context)
    target = target(session)
    {:ok, gateway} = ModelGateway.new(:work, base_url: "https://work.example.invalid/v1")

    {:ok, replacement} =
      ModelGateway.new(:work, base_url: "https://other.example.invalid/v1")

    kind = {:gateway_token, gateway}

    assert :ok = ModelGateway.install(registry, [replacement], context.credential_opts)
    assert {:error, :stale_gateway} = Session.begin_connection(session, target, kind, self())

    assert :ok = ModelGateway.install(registry, [gateway], context.credential_opts)
    assert {:ok, ref} = Session.begin_connection(session, target, kind, self())
    assert :ok = Session.register_connection_worker(session, target, ref, self())

    assert :ok = ModelGateway.install(registry, [replacement], context.credential_opts)

    assert {:error, :stale_gateway} =
             Session.commit_gateway_token(
               session,
               target,
               ref,
               gateway,
               ["test-model"],
               Secret.new("synthetic-test-input")
             )

    assert {:error, :enoent} = File.read(context.credential_path)
  end

  test "re-registering the same declaration makes a pending replacement leave the saved gateway intact",
       context do
    {session, registry} = start_gateway_session(context)
    {:ok, gateway} = ModelGateway.new(:work, base_url: "https://work.example.invalid/v1")
    :ok = ModelGateway.install(registry, [gateway], context.credential_opts)

    kind = {:gateway_token, gateway}
    target = target(session)
    {:ok, installed} = Session.begin_connection(session, target, kind, self())
    :ok = Session.register_connection_worker(session, target, installed, self())

    assert {:ok, %ConnectionSnapshot{target: target}} =
             Session.commit_gateway_token(
               session,
               target,
               installed,
               gateway,
               ["original-model"],
               Secret.new("synthetic-original-token")
             )

    installed_file = File.read!(context.credential_path)
    {:ok, replacement} = Session.begin_connection(session, target, kind, self())
    :ok = Session.register_connection_worker(session, target, replacement, self())
    :ok = ModelGateway.install(registry, [gateway], context.credential_opts)

    assert {:error, :stale_gateway} =
             Session.commit_gateway_token(
               session,
               target,
               replacement,
               gateway,
               ["replacement-model"],
               Secret.new("synthetic-replacement-token")
             )

    assert File.read!(context.credential_path) == installed_file
  end

  test "cancel before commit refuses storage and cancels only the bound worker reference",
       context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    target = target(session)
    {:ok, first} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    worker = cancellation_worker()
    assert :ok = Session.register_connection_worker(session, target, first, worker)
    assert :ok = Session.cancel_connection(session, target, first)
    assert_receive {:worker_cancelled, ^worker, ^first}

    assert {:error, :cancelled} =
             Session.commit_api_key(
               session,
               target,
               first,
               "openai",
               Secret.new("synthetic-late")
             )

    assert {:error, :enoent} = File.read(context.credential_path)

    {:ok, next} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    next_worker = cancellation_worker()
    assert :ok = Session.register_connection_worker(session, target, next, next_worker)
    assert {:error, :superseded} = Session.cancel_connection(session, target, first)

    assert {:error, :superseded} =
             Session.register_connection_worker(session, target, first, worker)

    refute_receive {:worker_cancelled, ^next_worker, _}
    assert :ok = Session.cancel_connection(session, target, next)
    assert_receive {:worker_cancelled, ^next_worker, ^next}
  end

  test "a stale OAuth failure cannot report an outcome for a replacement setup", context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    target = target(session)

    assert {:ok, first} =
             Session.begin_connection(session, target, :oauth_manual, self(), {self(), :first})

    assert {:ok, next} =
             Session.begin_connection(session, target, :oauth_manual, self(), {self(), :next})

    assert :ok = Session.report_oauth_failure(session, target, first, :authorization_failed)
    assert Session.editor_snapshot(session).connection.operation == {:connecting, next}
    refute_received {:agent_event, ^session, {:oauth_acquisition_failed, :first, _, _, _}}

    assert :ok = Session.report_oauth_failure(session, target, next, :authorization_failed)

    assert_receive {:agent_event, ^session,
                    {:oauth_acquisition_failed, :next, ^target, ^next, :authorization_failed}}

    assert Session.editor_snapshot(session).connection.operation == :idle
  end

  test "manual OAuth retries malformed input and commits only from the admitted worker",
       context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    target = target(session)
    owner = self()
    path = Keyword.fetch!(context.credential_opts, :oauth_path)
    assert {:ok, ref} = Session.begin_connection(session, target, :oauth_manual, owner)

    notify = fn notice -> send(owner, {:manual_ready, notice}) end

    exchange = fn "synthetic-code", verifier, _port when is_binary(verifier) ->
      {:ok,
       %{access: "synthetic-access", refresh: "synthetic-refresh", expires: nil, account_id: nil}}
    end

    worker =
      start_supervised!(
        {Task,
         fn ->
           Flow.run_connection(target, ref, :oauth_manual, owner, notify, exchange_fun: exchange)
         end},
        id: make_ref()
      )

    assert {:error, :not_connection_actor} =
             Session.commit_oauth(session, target, ref, Secret.new(%{}))

    assert :ok = Session.request_connection_worker(session, target, ref, worker)

    assert_receive {:manual_ready,
                    %MingaAgent.OAuth.ManualReady{
                      target: ^target,
                      operation_ref: ^ref,
                      worker: ^worker,
                      flow_ref: flow_ref
                    }}

    assert {:error, :invalid_input} =
             Flow.complete_connection(worker, ref, flow_ref, Secret.new(""))

    assert {:error, :refused} =
             Flow.complete_connection(worker, make_ref(), flow_ref, Secret.new("synthetic-code"))

    assert {:error, :enoent} = File.read(path)

    assert {:ok, :openai} =
             Flow.complete_connection(worker, ref, flow_ref, Secret.new("synthetic-code"))

    assert File.read!(path) =~ "synthetic-access"
    assert Session.editor_snapshot(session).connection.operation == :idle
  end

  test "supersession fences the old writer before any credential bytes change", context do
    assert :ok = Credentials.store("openai", "synthetic-prior", context.credential_opts)
    before = File.read!(context.credential_path)
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    target = target(session)
    {:ok, first} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    worker = cancellation_worker()
    assert :ok = Session.register_connection_worker(session, target, first, worker)
    {:ok, second} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    assert_receive {:worker_cancelled, ^worker, ^first}

    assert {:error, :superseded} =
             Session.commit_api_key(
               session,
               target,
               first,
               "openai",
               Secret.new("synthetic-late")
             )

    assert File.read!(context.credential_path) == before

    assert :ok = Session.register_connection_worker(session, target, second, self())

    assert {:ok, %ConnectionSnapshot{}} =
             Session.commit_api_key(
               session,
               target,
               second,
               "openai",
               Secret.new("synthetic-new")
             )

    assert {:ok, "synthetic-new", :file} = Credentials.resolve("openai", context.credential_opts)
    assert {:error, :already_committed} = Session.cancel_connection(session, target, second)

    assert {:error, :already_committed} =
             Session.commit_api_key(
               session,
               target,
               second,
               "openai",
               Secret.new("synthetic-replay")
             )
  end

  test "committed replacement invalidates setup including A to B to A model changes", context do
    model_a = "openai:model-a"
    model_b = "openai:model-b"
    opts_a = ModelSelectionFixture.resolver_opts(model_id: "model-a")
    opts_b = ModelSelectionFixture.resolver_opts(model_id: "model-b")
    merged_models = Keyword.get(opts_a, :models) ++ Keyword.get(opts_b, :models)
    multi_model_opts = Keyword.put(opts_a, :models, merged_models)

    assert :ok = Credentials.store("openai", "synthetic-configured", context.credential_opts)

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: model_a,
          credential_opts: context.credential_opts,
          config: %MingaAgent.Config{},
          model_resolver_opts: Keyword.delete(multi_model_opts, :credential_snapshot)
        ]
      )

    assert :ok = Session.subscribe(session)
    original = target(session)
    {:ok, ref} = Session.begin_connection(session, original, {:api_key, "openai"}, self())
    assert :ok = Session.set_model(session, model_b, Call.timeout())
    second = target(session)
    assert second.epoch != original.epoch
    assert :ok = Session.set_model(session, model_a, Call.timeout())
    returned = target(session)
    assert returned.epoch != original.epoch
    assert returned.epoch != second.epoch

    assert {:error, :stale_target} =
             Session.commit_api_key(
               session,
               original,
               ref,
               "openai",
               Secret.new("synthetic-late")
             )

    assert {:error, :stale_target} = Session.retry_connection(session, original)

    assert {:error, :stale_target} =
             Session.begin_connection(session, original, {:api_key, "openai"}, self())
  end

  test "failed load preserves the live target, committed same-record loads always invalidate",
       context do
    session = start_session(context, session_store_dir: context.tmp_dir)
    assert :ok = Session.subscribe(session)
    original = target(session)
    {:ok, ref} = Session.begin_connection(session, original, {:api_key, "openai"}, self())
    assert {:error, _reason} = Session.load_session(session, "missing-record")
    assert target(session) == original
    id = Session.session_id(session)

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "test:loaded",
                 usage: Session.usage(session),
                 messages: [],
                 continuation: Continuation.new()
               },
               context.tmp_dir
             )

    assert :ok = Session.load_session(session, id)
    assert target(session).session_id == original.session_id
    assert target(session).epoch != original.epoch

    assert {:error, :stale_target} =
             Session.commit_api_key(session, original, ref, "openai", Secret.new("synthetic-key"))

    loaded = target(session)
    assert :ok = Session.load_session(session, id)
    assert target(session).epoch != loaded.epoch
  end

  test "new conversation makes even an earlier committed operation stale", context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    original = target(session)
    {:ok, ref} = Session.begin_connection(session, original, {:api_key, "openai"}, self())
    assert :ok = Session.register_connection_worker(session, original, ref, self())

    assert {:ok, _connection} =
             Session.commit_api_key(session, original, ref, "openai", Secret.new("synthetic-key"))

    assert {:error, :already_committed} = Session.cancel_connection(session, original, ref)
    assert :ok = Session.new_session(session)
    assert {:error, :stale_target} = Session.cancel_connection(session, original, ref)
  end

  test "storage failure preserves selection, epoch, previous bytes and readiness", context do
    assert :ok = Credentials.store("openai", "synthetic-prior", context.credential_opts)
    before = File.read!(context.credential_path)

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: ModelSelectionFixture.model_intent(),
          config: %MingaAgent.Config{},
          credential_opts: context.credential_opts,
          model_resolver_opts: resolver_opts()
        ]
      )

    previous = Session.editor_snapshot(session)
    assert previous.model_selection != nil
    assert :ok = Session.subscribe(session)
    directory = Path.dirname(context.credential_path)
    File.chmod!(directory, 0o500)

    try do
      {:ok, ref} =
        Session.begin_connection(
          session,
          previous.connection.target,
          {:api_key, "openai"},
          self()
        )

      assert :ok =
               Session.register_connection_worker(
                 session,
                 previous.connection.target,
                 ref,
                 self()
               )

      assert {:error, :credential_store_failed} =
               Session.commit_api_key(
                 session,
                 previous.connection.target,
                 ref,
                 "openai",
                 Secret.new("synthetic-new")
               )

      assert File.read!(context.credential_path) == before
      current = Session.editor_snapshot(session)
      assert current.connection.target == previous.connection.target
      assert current.model_selection == previous.model_selection
      assert current.credential_readiness == previous.credential_readiness

      assert {:error, :credential_store_failed} =
               Session.cancel_connection(session, previous.connection.target, ref)
    after
      File.chmod!(directory, 0o700)
    end
  end

  test "owner death and worker death retire only their exact operation", context do
    session = start_session(context)
    target = target(session)
    owner = start_supervised!({Agent, fn -> nil end})
    assert :ok = Session.subscribe(session, owner, role: :driver)
    worker = cancellation_worker()
    {:ok, ref} = Session.begin_connection(session, target, {:api_key, "openai"}, owner)

    assert :ok =
             Agent.get(owner, fn _ ->
               Session.register_connection_worker(session, target, ref, worker)
             end)

    monitor = Process.monitor(owner)
    Agent.stop(owner)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    assert_receive {:worker_cancelled, ^worker, ^ref}

    assert {:error, :cancelled} =
             Session.commit_api_key(session, target, ref, "openai", Secret.new("synthetic-key"))

    assert :ok = Session.subscribe(session)
    assert_receive {:agent_event, ^session, {:connection_changed, %{operation: :idle}}}
    worker = waiting_process()
    {:ok, next} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    assert :ok = Session.register_connection_worker(session, target, next, worker)

    assert_receive {:agent_event, ^session,
                    {:connection_changed, %{operation: {:connecting, ^next}}}}

    send(worker, :stop)
    assert_receive {:agent_event, ^session, {:connection_changed, %{operation: :idle}}}

    assert {:error, :cancelled} =
             Session.commit_api_key(session, target, next, "openai", Secret.new("synthetic-key"))
  end

  test "commits refresh the originating Session only and never submit or replay a retained draft",
       context do
    test = self()

    snapshot = fn ->
      facts = Credentials.snapshot(context.credential_opts)
      send(test, {:acquired, self(), Snapshot.locally_configured?(facts)})
      facts
    end

    first = start_session(context, credentials_snapshot_fn: snapshot)
    assert :ok = Session.subscribe(first)
    second = start_session(context, credentials_snapshot_fn: snapshot)
    assert_receive {:acquired, ^first, false}
    assert_receive {:acquired, ^second, false}
    messages = Session.messages(first)
    target = target(first)
    {:ok, ref} = Session.begin_connection(first, target, {:api_key, "openai"}, self())
    assert :ok = Session.register_connection_worker(first, target, ref, self())

    assert {:ok, connection} =
             Session.commit_api_key(first, target, ref, "openai", Secret.new("synthetic-local"))

    assert connection.credential_readiness == :configured
    assert_receive {:acquired, ^first, true}
    refute_receive {:acquired, ^second, _}
    assert Session.messages(first) == messages
    assert Session.status(first) == :idle
    assert :ok = Session.retry_connection(first, connection.target)
    assert_receive {:acquired, ^first, true}
    refute_receive {:acquired, ^second, _}
    assert Session.messages(first) == messages
    assert Session.status(first) == :idle
  end

  test "method mismatch and malformed material never persist or replace the selection", context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    target = target(session)

    assert {:error, :unsupported_method} =
             Session.begin_connection(session, target, {:api_key, "unknown"}, self())

    {:ok, ref} = Session.begin_connection(session, target, {:api_key, "openai"}, self())
    assert :ok = Session.register_connection_worker(session, target, ref, self())

    assert {:error, :method_mismatch} =
             Session.commit_api_key(session, target, ref, "anthropic", Secret.new("synthetic"))

    assert {:error, :invalid_secret} =
             Session.commit_api_key(session, target, ref, "openai", Secret.new("synthetic\nkey"))

    assert target(session) == target
    assert {:error, :enoent} = File.read(context.credential_path)
  end

  test "only the editor's registered writer can save while its admitted driver is attached",
       context do
    assert :ok = Credentials.store("openai", "synthetic-prior", context.credential_opts)
    before = File.read!(context.credential_path)
    session = start_session(context)
    target = target(session)
    driver = waiting_process()
    writer = start_supervised!({Agent, fn -> nil end})
    assert :ok = Session.subscribe(session, driver, role: :driver)

    assert {:ok, ref} =
             Session.begin_connection(session, target, {:api_key, "openai"}, self(), {driver, 1})

    commit = fn _ ->
      Session.commit_api_key(session, target, ref, "openai", Secret.new("synthetic-refused"))
    end

    assert {:error, :not_connection_actor} =
             Agent.get(writer, fn _ ->
               Session.register_connection_worker(session, target, ref, self())
             end)

    assert {:error, :not_connection_actor} = Agent.get(writer, commit)

    assert {:error, :not_connection_actor} =
             Agent.get(writer, fn _ -> Session.cancel_connection(session, target, ref) end)

    assert :ok = Session.register_connection_worker(session, target, ref, writer)
    assert {:error, :not_connection_actor} = commit.(nil)
    assert :ok = Session.unsubscribe(session, driver)
    assert {:error, :cancelled} = Agent.get(writer, commit)
    assert File.read!(context.credential_path) == before
  end

  test "a successful save follows its post-commit connection snapshot on the driver stream",
       context do
    session = start_session(context)
    target = target(session)
    assert :ok = Session.subscribe(session)
    assert_receive {:agent_event, ^session, {:connection_changed, _snapshot}}
    owner = self()
    kind = {:api_key, "openai"}
    {:ok, ref} = Session.begin_connection(session, target, kind, owner, {owner, 1})

    assert {:connection_changed, %{operation: {:connecting, ^ref}}} =
             next_connection_event(session)

    assert {:connection_input_requested, 1, ^target, ^ref, ^kind} = next_connection_event(session)
    assert :ok = Session.register_connection_worker(session, target, ref, self())

    assert {:ok, snapshot} =
             Session.commit_api_key(session, target, ref, "openai", Secret.new("synthetic-saved"))

    assert next_connection_event(session) == {:connection_changed, snapshot}
    assert next_connection_event(session) == {:connection_api_key_saved, 1, snapshot.target, ref}
  end

  test "a different OAuth account cannot overwrite the pinned route credential", context do
    path = Keyword.fetch!(context.credential_opts, :oauth_path)

    tokens = %{
      access: "original-access",
      refresh: "original-refresh",
      expires: System.system_time(:millisecond) + 3_600_000,
      account_id: "original-account"
    }

    assert :ok = MingaAgent.OAuth.write_oauth_file(tokens, path)
    original = File.read!(path)
    resolver = ModelSelectionFixture.resolver_opts(model_id: "gpt-5.5")
    [model] = resolver[:models]

    model =
      update_in(
        model.execution.text,
        &%{
          &1
          | family: "openai_responses_compatible",
            wire_protocol: "openai_responses",
            path: "/v1/responses"
        }
      )

    resolver =
      resolver
      |> Keyword.put(:models, [model])
      |> Keyword.put(:credential_snapshot, Credentials.snapshot(context.credential_opts))

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: "openai_codex:gpt-5.5",
          credential_opts: context.credential_opts,
          config: %MingaAgent.Config{},
          model_resolver_opts: resolver
        ]
      )

    before = Session.editor_snapshot(session).connection
    assert :ok = Session.subscribe(session)
    assert %{credential: %{account_id: "original-account"}} = before.model_selection
    assert {:ok, ref} = Session.begin_connection(session, before.target, :oauth_manual, self())
    assert :ok = Session.register_connection_worker(session, before.target, ref, self())

    replacement =
      Secret.new(%{tokens | access: "replacement-access", account_id: "other-account"})

    assert {:error, :account_mismatch} =
             Session.commit_oauth(session, before.target, ref, replacement)

    assert File.read!(path) == original
    after_failure = Session.editor_snapshot(session).connection
    assert after_failure.model_selection == before.model_selection
    assert after_failure.operation == :idle
  end

  test "native unconfigured readiness preserves typed resolver failure, without startup or provider requests",
       context do
    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: ModelSelectionFixture.model_intent(),
          credential_opts: context.credential_opts,
          config: %MingaAgent.Config{},
          model_resolver_opts: resolver_opts()
        ]
      )

    connection = Session.editor_snapshot(session).connection
    assert connection.credential_readiness == :unconfigured
    assert connection.provider_phase == :stopped
    assert {:resolution, _typed_problem} = connection.problem
    assert ConnectionSnapshot.status(connection) != :ready
    previous = connection.target
    assert {:error, :no_available_model} = Session.cycle_model(session)

    assert {:error, _reason} =
             Session.set_model(session, "openai:model-not-in-fixture", Call.timeout())

    assert target(session) == previous
  end

  test "accepted model and thinking choices become defaults for new conversations after restart",
       context do
    alias Minga.Config.{Options, Writer}
    alias MingaAgent.ModelSelection

    options = start_supervised!({Options, name: nil})
    path = Path.join(context.tmp_dir, "gui_settings.exs")
    writer = start_supervised!({Writer, name: nil, path: path})
    assert :ok = Credentials.store("openai", "synthetic-key", context.credential_opts)
    resolver = resolver_opts()
    [first] = resolver[:models]
    [second] = ModelSelectionFixture.resolver_opts(model_id: "second-model")[:models]

    provider_opts = [
      credential_opts: context.credential_opts,
      config: %MingaAgent.Config{},
      model_resolver_opts: Keyword.put(resolver, :models, [first, second])
    ]

    opts = [
      provider: MingaAgent.Providers.Native,
      provider_opts: provider_opts,
      options_server: options,
      model_defaults: {options, writer}
    ]

    assert {:ok, _} = Options.set(options, :agent_model, ModelSelectionFixture.model_intent())
    other = start_session(context, opts)
    session = start_session(context, opts)

    assert :ok =
             Session.set_model_for_target(
               session,
               target(session),
               "openai:second-model",
               Call.timeout()
             )

    assert :ok = Session.set_thinking_level(session, "high")

    selected = Session.model_selection(session)
    assert selected.route.model_id == "second-model"
    assert selected.policy.reasoning.effort == "high"
    assert Session.model_selection(other).route.model_id == "test-model"

    assert {:error, _} = Session.set_model(session, "openai:missing-model", Call.timeout())
    assert {:error, _} = Session.set_thinking_level(session, "unsupported")

    fresh = start_session(context, opts)
    assert ModelSelection.id(Session.model_selection(fresh)) == ModelSelection.id(selected)
    assert Session.model_selection(fresh).policy.reasoning.effort == "high"

    assert :ok = Writer.flush(writer)
    restarted_options = start_supervised!({Options, name: nil}, id: :restarted_options)
    Process.put(:minga_config_options, restarted_options)
    Code.eval_file(path)
    Process.delete(:minga_config_options)

    restarted_opts =
      Keyword.merge(opts,
        options_server: restarted_options,
        model_defaults: {restarted_options, writer}
      )

    restarted = start_session(context, restarted_opts)
    assert ModelSelection.id(Session.model_selection(restarted)) == ModelSelection.id(selected)
    assert Session.model_selection(restarted).policy.reasoning.effort == "high"

    assert :ok = Credentials.revoke("openai", context.credential_opts)
    deferred = start_session(context, restarted_opts)
    assert Session.model_selection(deferred) == nil

    assert :ok = Credentials.store("openai", "synthetic-key", context.credential_opts)
    assert :ok = Session.refresh_credentials(deferred)
    assert ModelSelection.id(Session.model_selection(deferred)) == ModelSelection.id(selected)
    assert Session.model_selection(deferred).policy.reasoning.effort == "high"

    assert {:ok, _} = Options.set(restarted_options, :agent_thinking_level, "unsupported")
    fallback = start_session(context, restarted_opts)
    assert ModelSelection.id(Session.model_selection(fallback)) == ModelSelection.id(selected)
    refute Session.model_selection(fallback).policy.reasoning.effort == "unsupported"

    assert {:ok, %{"level" => cycled}} = Session.cycle_thinking_level(session)
    assert Options.get(options, :agent_thinking_level) == cycled
  end

  test "native model cycling starts at the first candidate when the active route is not listed",
       context do
    assert :ok = Credentials.store("openai", "synthetic-key", context.credential_opts)
    resolver = resolver_opts()
    [first] = resolver[:models]
    [hidden] = ModelSelectionFixture.resolver_opts(model_id: "hidden-model")[:models]

    [second] =
      [model_id: "second-model", display_name: "Z Model"]
      |> ModelSelectionFixture.resolver_opts()
      |> Keyword.fetch!(:models)

    routes = [
      {[first], ["Test Model", "Test Model"]},
      {[second, first], ["Test Model", "Z Model", "Test Model"]}
    ]

    for {listed, rotation} <- routes do
      models = [%{hidden | catalog_only: true} | listed]

      session =
        start_session(context,
          provider: MingaAgent.Providers.Native,
          provider_opts: [
            model: "openai:hidden-model",
            config: %MingaAgent.Config{},
            credential_opts: context.credential_opts,
            model_resolver_opts: Keyword.put(resolver, :models, models)
          ]
        )

      assert Session.model_selection(session).route.model_id == "hidden-model"

      for name <- rotation do
        assert {:ok, %{"model" => ^name}} = Session.cycle_model(session)
      end
    end
  end

  test "a first native model activation retires setup for the unconfigured target", context do
    intent = ModelSelectionFixture.model_intent()

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: intent,
          credential_opts: context.credential_opts,
          config: %MingaAgent.Config{},
          model_resolver_opts: resolver_opts()
        ]
      )

    assert :ok = Session.subscribe(session)
    original = target(session)
    assert original.selection_id == nil
    assert {:ok, ref} = Session.begin_connection(session, original, {:api_key, "openai"}, self())
    worker = cancellation_worker()
    assert :ok = Session.register_connection_worker(session, original, ref, worker)
    assert :ok = Credentials.store("openai", "synthetic-configured", context.credential_opts)
    assert :ok = Session.set_model_for_target(session, original, intent, Call.timeout())
    assert_receive {:worker_cancelled, ^worker, ^ref}

    assert %{target: activated, operation: :idle} = Session.editor_snapshot(session).connection
    assert activated.selection_id != nil
    assert activated.epoch != original.epoch
    assert Session.cancel_connection(session, original, ref) == {:error, :stale_target}
  end

  test "a native start without a model reports the problem through the connection, not the transcript, and selecting a model clears it",
       context do
    intent = ModelSelectionFixture.model_intent()

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          model: intent,
          credential_opts: context.credential_opts,
          config: %MingaAgent.Config{},
          model_resolver_opts: resolver_opts()
        ]
      )

    assert {:resolution, _problem} = Session.editor_snapshot(session).connection.problem
    assert system_errors(session) == []

    assert :ok = Credentials.store("openai", "synthetic-configured", context.credential_opts)
    assert :ok = Session.set_model_for_target(session, target(session), intent, Call.timeout())

    assert Session.editor_snapshot(session).connection.problem == nil
    assert system_errors(session) == []
  end

  test "restoring a session drops a selection error saved before the model was selected",
       context do
    session = start_session(context, session_store_dir: context.tmp_dir)
    id = Session.session_id(session)

    stale =
      {:system,
       "Model selection needs correction: No executable model route is available. Open /model to choose an on-device model or connect a provider.",
       :error}

    kept_error = {:system, "Provider request failed", :error}

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "test:loaded",
                 usage: Session.usage(session),
                 messages: [
                   {:system, "Session started", :info},
                   stale,
                   {:user, "hello"},
                   kept_error
                 ],
                 continuation: Continuation.new()
               },
               context.tmp_dir
             )

    assert :ok = Session.load_session(session, id)

    assert Session.messages(session) == [
             {:system, "Session started", :info},
             {:user, "hello"},
             kept_error
           ]
  end

  test "public Apple model changes need readiness and cannot commit to a replacement conversation",
       context do
    owner = self()

    probe = fn ->
      if Process.get(:controlled_apple_selection_probe) do
        send(owner, {:apple_selection_probe, self()})

        receive do
          {:finish_apple_probe, result} -> result
        end
      else
        {:error, :helper_missing}
      end
    end

    session =
      start_session(context,
        provider: MingaAgent.Providers.Native,
        provider_opts: [
          credential_opts: context.credential_opts,
          model_resolver_opts: Keyword.put(resolver_opts(), :apple_availability_fn, probe)
        ]
      )

    original = target(session)

    direct =
      Task.async(fn ->
        Process.put(:controlled_apple_selection_probe, true)
        Session.set_model(session, "apple:system", Call.timeout())
      end)

    assert_receive {:apple_selection_probe, caller}
    assert caller == direct.pid
    assert Session.model_selection(session) == nil
    send(caller, {:finish_apple_probe, {:error, :helper_missing}})
    assert {:error, message} = Task.await(direct, wait_timeout())
    assert message =~ "does not include the Apple Intelligence helper"
    assert target(session) == original

    targeted =
      Task.async(fn ->
        Process.put(:controlled_apple_selection_probe, true)
        Session.set_model_for_target(session, original, "apple:system", Call.timeout())
      end)

    assert_receive {:apple_selection_probe, caller}
    assert caller == targeted.pid
    assert :ok = Session.new_session(session)
    assert target(session) != original
    send(caller, {:finish_apple_probe, {:ok, 4_096}})
    assert {:error, :stale_target} = Task.await(targeted, wait_timeout())
    assert Session.model_selection(session) == nil

    Process.put(:controlled_apple_selection_probe, true)

    assert {:error, :stale_target} =
             Session.set_model_for_target(session, original, "apple:system", Call.timeout())

    refute_received {:apple_selection_probe, _}
  end

  test "structured provider auth failure differs from ordinary tool failure", context do
    session = start_session(context)

    send(
      session,
      {:agent_provider_lifecycle_event, %Event.Error{kind: :tool_error, message: "auth failed"}}
    )

    assert Session.editor_snapshot(session).connection.problem == nil

    send(
      session,
      {:agent_provider_lifecycle_event,
       %Event.Error{kind: :auth_failed, message: "no string clues"}}
    )

    connection = Session.editor_snapshot(session).connection
    assert connection.problem == {:provider, :auth_failed}
    assert ConnectionSnapshot.status(connection) == :credential_failure
    assert connection.credential_readiness == :configured
    assert :ok = Session.retry_connection(session, connection.target)
    assert Session.editor_snapshot(session).connection.problem == nil
  end

  test "begin_connection requires an active driver and rejects viewer owners", context do
    session = start_session(context)
    target = target(session)

    assert {:error, :not_driver} =
             Session.begin_connection(session, target, {:api_key, "openai"}, self())

    driver = Process.whereis(:init)
    assert :ok = Session.subscribe(session, driver, role: :driver)
    assert :ok = Session.subscribe(session, self(), role: :viewer)

    assert {:error, :not_driver} =
             Session.begin_connection(session, target, {:api_key, "openai"}, self())

    assert {:error, :not_driver} =
             Session.begin_connection(session, target, {:api_key, "openai"}, self(), {driver, 1})

    unsubscribed = spawn_link(fn -> receive do: (:stop -> :ok) end)

    assert {:error, :not_driver} =
             Session.begin_connection(session, target, {:api_key, "openai"}, unsubscribed)

    assert {:ok, _ref} =
             Session.begin_connection(
               session,
               target,
               {:api_key, "openai"},
               unsubscribed,
               {driver, 1}
             )

    send(unsubscribed, :stop)
  end

  test "session credential commit enforces exact registered writer and admitted method without dropping pending work",
       context do
    session = start_session(context)
    assert :ok = Session.subscribe(session)
    current = target(session)
    {:ok, ref} = Session.begin_connection(session, current, {:api_key, "openai"}, self())
    assert :ok = Session.register_connection_worker(session, current, ref, self())

    wrong_caller_task =
      Task.async(fn ->
        Session.commit_api_key(session, current, ref, "openai", Secret.new("wrong-writer"))
      end)

    assert {:error, :not_connection_actor} = Task.await(wrong_caller_task)

    assert {:error, :method_mismatch} =
             Session.commit_api_key(
               session,
               current,
               ref,
               "anthropic",
               Secret.new("wrong-method")
             )

    assert {:ok, snapshot} =
             Session.commit_api_key(session, current, ref, "openai", Secret.new("valid-key"))

    assert snapshot.operation == :idle
  end

  defp resolver_opts do
    Keyword.delete(ModelSelectionFixture.resolver_opts(), :credential_snapshot)
  end

  defp start_session(context, extra \\ []) do
    opts =
      Keyword.merge(
        [
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [credential_opts: context.credential_opts],
          persist?: false,
          hooks_enabled?: false,
          session_start_hook_enabled?: false,
          recover_interrupted_work?: false
        ],
        extra
      )

    session = start_supervised!({Session, opts}, id: make_ref())
    Session.editor_snapshot(session)
    session
  end

  defp target(session), do: Session.editor_snapshot(session).connection.target

  defp system_errors(session),
    do: Enum.filter(Session.messages(session), &match?({:system, _text, :error}, &1))

  defp waiting_process do
    start_supervised!(
      {Task,
       fn ->
         receive do
           :stop -> :ok
         end
       end},
      id: make_ref()
    )
  end

  defp cancellation_worker do
    test = self()

    start_supervised!(
      {Task,
       fn ->
         receive do
           {:connection_cancelled, ref} -> send(test, {:worker_cancelled, self(), ref})
         end
       end},
      id: make_ref()
    )
  end

  defp next_connection_event(session) do
    receive do
      {:agent_event, ^session, {event, _snapshot} = message} when event == :connection_changed ->
        message

      {:agent_event, ^session, {:connection_input_requested, _, _, _, _} = message} ->
        message

      {:agent_event, ^session, {:connection_api_key_saved, _, _, _} = message} ->
        message
    after
      wait_timeout() -> flunk("timed out waiting for connection event")
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
