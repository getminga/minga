defmodule MingaAgent.SessionProviderSwitchTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias Minga.Extension.ContributionCleanup
  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel

  defmodule StubExternalProvider do
    @behaviour MingaAgent.Provider
    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: Call.call(pid, {:send_prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, request_id), do: Call.call(pid, {:abort, request_id})

    @impl MingaAgent.Provider
    def new_session(pid), do: Call.call(pid, :new_session)

    @impl MingaAgent.Provider
    def get_state(pid), do: Call.call(pid, :get_state)

    @impl GenServer
    def init(opts) do
      subscriber = Keyword.fetch!(opts, :subscriber)
      {:ok, %{subscriber: subscriber, pending_approval: nil}}
    end

    @impl GenServer
    def handle_call({:send_prompt, request}, _from, state) do
      sub = state.subscriber
      req_id = request.request_id

      auth_error? =
        Enum.any?(request.messages, fn
          %{role: :user, content: content} ->
            String.contains?(
              inspect(content, limit: :infinity, printable_limit: :infinity),
              "AUTH_ERROR"
            )

          _other ->
            false
        end)

      if auth_error? do
        send(sub, {:agent_provider_event, req_id, %Event.AgentStart{}})

        send(
          sub,
          {:agent_provider_event, req_id,
           %Event.Error{
             kind: :auth_failed,
             message: "Antigravity CLI is not signed in. Run: agy",
             provider: "agy_acp"
           }}
        )

        send(sub, {:agent_provider_event, req_id, %Event.AgentEnd{usage: nil}})
        {:reply, :ok, state}
      else
        send(sub, {:agent_provider_event, req_id, %Event.AgentStart{}})
        send(sub, {:agent_provider_event, req_id, %Event.ThinkingDelta{delta: "planning"}})
        send(sub, {:agent_provider_event, req_id, %Event.TextDelta{delta: "Working on it. "}})

        send(
          sub,
          {:agent_provider_event, req_id,
           %Event.ToolStart{tool_call_id: "call_1", name: "shell", args: %{"cmd" => "echo hi"}}}
        )

        send(
          sub,
          {:agent_provider_event, req_id,
           %Event.ToolApproval{
             tool_call_id: "call_1",
             name: "shell",
             args: %{"cmd" => "echo hi"},
             reply_to: self()
           }}
        )

        {:reply, :ok, %{state | pending_approval: {req_id, "call_1"}}}
      end
    end

    def handle_call({:abort, _request_id}, _from, state), do: {:reply, :ok, state}
    def handle_call(:new_session, _from, state), do: {:reply, :ok, state}

    def handle_call(:get_state, _from, state) do
      {:reply,
       {:ok,
        %{
          model: %{id: "agy-default", name: "Antigravity (ACP)", provider: "agy_acp"},
          is_streaming: false,
          token_usage: nil
        }}, state}
    end

    @impl GenServer
    def handle_info(
          {:tool_approval_response, "call_1", decision},
          %{pending_approval: {req_id, "call_1"}} = state
        ) do
      sub = state.subscriber

      send(
        sub,
        {:agent_provider_event, req_id,
         %Event.ToolEnd{
           tool_call_id: "call_1",
           name: "shell",
           outcome: :complete,
           result: "decision=#{decision}",
           is_error: false
         }}
      )

      send(sub, {:agent_provider_event, req_id, %Event.TextDelta{delta: "Done."}})
      send(sub, {:agent_provider_event, req_id, %Event.AgentEnd{usage: nil}})
      {:noreply, %{state | pending_approval: nil}}
    end

    def handle_info(_msg, state), do: {:noreply, state}
  end

  # The first catalog load takes seconds. Pay it here, not inside a session call's deadline.
  setup_all do
    _providers = LLMDB.providers()
    :ok
  end

  setup do
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    registry = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")

    start_supervised!({Registry, keys: :duplicate, name: events})

    start_supervised!(%{
      id: registry,
      start: {ProviderRegistry, :start_link, [[name: registry, events: events]]}
    })

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "agy_acp",
        source: :config,
        module: StubExternalProvider,
        display_name: "Antigravity (ACP)"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "user@example.com"})

    {:ok, session} =
      start_supervised(
        {Session,
         id: "switch-test-#{System.unique_integer([:positive])}",
         provider_registry: registry,
         events_registry: events,
         provider_opts: [credential_opts: [env: %{"OPENAI_API_KEY" => "sk-test-switch-back"}]],
         persist?: false,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn ->
           MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
         end}
      )

    :ok = Session.subscribe(session)

    {:ok, session: session, registry: registry, reporter: reporter, events: events}
  end

  test "switches to an external provider, streams events, and round-trips tool approval", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())
    provider_pid = active_provider_pid(session)
    assert is_pid(provider_pid) and Process.alive?(provider_pid)

    assert :ok = Session.send_prompt(session, "Run echo")

    assert_receive {:agent_event, ^session, {:approval_pending, approval}}
    assert approval.name == "shell"

    assert :ok = Session.respond_to_approval(session, approval.target, :approve)

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{result: "decision=approve"}}}

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  test "switching between native and an external provider records each notice as transcript activity",
       %{session: session, registry: registry} do
    :ok = MingaAgent.ProviderPacks.Native.register(registry)
    previous_activity = Session.metadata(session).last_message_at

    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())

    assert List.last(Session.messages(session)) ==
             {:system, "Switched agent provider to Antigravity (ACP).", :info}

    external_activity = Session.metadata(session).last_message_at
    assert DateTime.after?(external_activity, previous_activity)

    provider_pid = active_provider_pid(session)
    ref = Process.monitor(provider_pid)

    assert :ok = Session.set_model(session, "openai:gpt-4o", Call.timeout())
    assert_receive {:DOWN, ^ref, :process, ^provider_pid, _reason}
    assert Call.state(session).provider.id == "native"

    assert List.last(Session.messages(session)) ==
             {:system, "Switched agent provider to native.", :info}

    assert DateTime.after?(Session.metadata(session).last_message_at, external_activity)
  end

  test "rejects switching to an unavailable provider with its remedy message", %{
    session: session,
    registry: registry,
    reporter: reporter
  } do
    :ok =
      ProviderRegistry.report_status(
        registry,
        reporter,
        {:unavailable, :not_signed_in, "Run: agy to sign in."}
      )

    assert {:error, "Run: agy to sign in."} =
             Session.set_provider(session, "agy_acp", Call.timeout())
  end

  test "unloading a provider's source terminates the active external provider process", %{
    session: session,
    registry: registry
  } do
    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())
    provider_pid = active_provider_pid(session)
    ref = Process.monitor(provider_pid)

    assert :ok = ProviderRegistry.unregister_source(registry, :config)
    assert_receive {:DOWN, ^ref, :process, ^provider_pid, _reason}
  end

  test "rejects switching to reserved native id via set_provider", %{session: session} do
    assert {:error, "Use /model to choose a native model."} =
             Session.set_provider(session, "native", Call.timeout())
  end

  test "list_skills returns empty lists instead of crashing on an external provider", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())
    assert {:ok, [], []} = Session.list_skills(session)
  end

  test "projects external provider display name into UIState.Panel and clears it on unload", %{
    session: session,
    registry: registry
  } do
    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())

    snapshot = Call.state(session).connection.published
    assert snapshot.provider_id == "agy_acp"
    assert snapshot.provider_display_name == "Antigravity (ACP)"

    ui = UIState.new() |> UIState.project_connection(snapshot)
    assert Panel.configured_model?(ui.panel)
    assert Panel.model_label(ui.panel) == "Antigravity (ACP)"

    assert :ok = ProviderRegistry.unregister_source(registry, :config)

    unloaded_snapshot = Call.state(session).connection.published
    assert ConnectionSnapshot.status(unloaded_snapshot) == :unconfigured
    unloaded_ui = UIState.project_connection(ui, unloaded_snapshot)
    refute Panel.configured_model?(unloaded_ui.panel)
  end

  test "unloading an active extension provider mid-approval drains CodeLease and unblocks switching",
       %{
         events: events,
         registry: registry
       } do
    source = {:extension, :acp_drain_test}

    {:ok, lease_server} =
      start_supervised(
        {CodeLease, name: Module.concat(__MODULE__, "Lease#{System.unique_integer([:positive])}")}
      )

    :ok = CodeLease.activate_source(source, [StubExternalProvider], server: lease_server)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "acp_drain",
        source: source,
        module: StubExternalProvider,
        display_name: "Drain ACP"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})

    {:ok, session} =
      start_supervised(
        {Session,
         id: "drain-test-#{System.unique_integer([:positive])}",
         provider_registry: registry,
         events_registry: events,
         provider_opts: [credential_opts: [env: %{"OPENAI_API_KEY" => "sk-test-drain"}]],
         persist?: false,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn ->
           MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
         end}
      )

    :ok = Session.subscribe(session)
    assert :ok = Session.set_provider(session, "acp_drain", Call.timeout())
    provider_pid = active_provider_pid(session)
    ref = Process.monitor(provider_pid)

    assert :ok = Session.send_prompt(session, "Run echo")
    assert_receive {:agent_event, ^session, {:approval_pending, _approval}}

    # Simulate QuiescenceTransition unregistering the provider before CodeLease drains:
    assert :ok = ProviderRegistry.unregister_source(registry, source)
    assert_receive {:DOWN, ^ref, :process, ^provider_pid, _reason}

    # Session is unwedged and ready to switch immediately.
    :ok = MingaAgent.ProviderPacks.Native.register(registry)
    assert :ok = Session.set_model(session, "openai:gpt-4o", Call.timeout())
    assert Call.state(session).provider.id == "native"
    _ = ContributionCleanup
  end

  test "passes through structured auth_failed messages from external providers verbatim", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "agy_acp", Call.timeout())
    assert :ok = Session.send_prompt(session, "AUTH_ERROR")

    assert_receive {:agent_event, ^session,
                    {:error, "Antigravity CLI is not signed in. Run: agy"}}
  end

  defmodule ModelAndForkExternalProvider do
    @behaviour MingaAgent.Provider
    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: Call.call(pid, {:send_prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, request_id), do: Call.call(pid, {:abort, request_id})

    @impl MingaAgent.Provider
    def new_session(pid), do: Call.call(pid, :new_session)

    @impl MingaAgent.Provider
    def get_state(pid), do: Call.call(pid, :get_state)

    @impl MingaAgent.Provider
    def set_model(pid, model), do: Call.call(pid, {:set_model, model})

    @impl MingaAgent.Provider
    def fork_session(pid), do: Call.call(pid, :fork_session)

    @impl GenServer
    def init(opts) do
      {:ok,
       %{
         subscriber: Keyword.fetch!(opts, :subscriber),
         session_id: Keyword.get(opts, :session_id),
         model: Keyword.get(opts, :model),
         set_model_calls: [],
         fork_calls: 0,
         set_model_result: :ok,
         fork_result: {:ok, "fork-1"}
       }}
    end

    @impl GenServer
    def handle_call({:configure_test, key, val}, _from, state) do
      {:reply, :ok, Map.put(state, key, val)}
    end

    def handle_call({:send_prompt, request}, _from, state) do
      sub = state.subscriber
      req_id = request.request_id
      send(sub, {:agent_provider_event, req_id, %Event.AgentStart{}})
      send(sub, {:agent_provider_event, req_id, %Event.TextDelta{delta: "External reply."}})
      send(sub, {:agent_provider_event, req_id, %Event.AgentEnd{usage: nil}})
      {:reply, :ok, state}
    end

    def handle_call({:abort, _request_id}, _from, state), do: {:reply, :ok, state}
    def handle_call(:new_session, _from, state), do: {:reply, :ok, state}

    def handle_call(:get_state, _from, state) do
      {:reply,
       {:ok,
        %{
          model: state.model || "default",
          is_streaming: false,
          token_usage: nil
        }}, state}
    end

    def handle_call({:set_model, model}, _from, state) do
      state = %{state | set_model_calls: [model | state.set_model_calls]}

      case state.set_model_result do
        :ok -> {:reply, :ok, %{state | model: model}}
        {:error, _reason} = err -> {:reply, err, state}
      end
    end

    def handle_call(:fork_session, _from, state) do
      {:reply, state.fork_result, %{state | fork_calls: state.fork_calls + 1}}
    end
  end

  @tag :tmp_dir
  test "external provider model selection, session_id, persistence, restore, and fork_session", %{
    tmp_dir: tmp_dir
  } do
    events = Module.concat(__MODULE__, "ModelForkEvents#{System.unique_integer([:positive])}")
    registry = Module.concat(__MODULE__, "ModelForkRegistry#{System.unique_integer([:positive])}")

    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "model_ext",
        source: :config,
        module: ModelAndForkExternalProvider,
        display_name: "Model Ext"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})

    session_id = "ext-session-#{System.unique_integer([:positive])}"

    {:ok, session} =
      start_supervised(
        {Session,
         session_id: session_id,
         provider_registry: registry,
         events_registry: events,
         session_store_dir: tmp_dir,
         persist?: true,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end},
        id: :ext_session_1
      )

    :ok = Session.subscribe(session)

    # 1. Switch to external provider with a specific model
    assert :ok = Session.set_provider(session, "model_ext", model: "claude-sonnet-4")

    pid1 = active_provider_pid(session)
    assert %{session_id: ^session_id, model: "claude-sonnet-4"} = Call.state(pid1)

    snapshot1 = Call.state(session).connection.published
    assert snapshot1.provider_id == "model_ext"
    assert snapshot1.provider_model_name == "claude-sonnet-4"
    ui1 = UIState.new() |> UIState.project_connection(snapshot1)
    assert Panel.model_label(ui1.panel) == "claude-sonnet-4"

    # 2. Switch model while already on the external provider via set_provider_for_target
    assert :ok =
             Session.set_provider_for_target(
               session,
               snapshot1.target,
               "model_ext",
               model: "claude-opus-4"
             )

    assert active_provider_pid(session) == pid1
    assert %{set_model_calls: ["claude-opus-4"]} = Call.state(pid1)

    snapshot2 = Call.state(session).connection.published
    assert snapshot2.provider_model_name == "claude-opus-4"

    # 3. Direct set_model also updates provider_model_name and connection snapshot
    assert :ok = Session.set_model(session, "claude-haiku-4")
    assert %{set_model_calls: ["claude-haiku-4", "claude-opus-4"]} = Call.state(pid1)
    assert Call.state(session).connection.published.provider_model_name == "claude-haiku-4"

    # 4. Run a turn so transcript & continuation record an external boundary, then branch with fork_session
    assert :ok = Session.send_prompt(session, "Hello external")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    first_answer =
      Enum.find_index(Session.messages(session), &match?({:assistant, _text}, &1))

    assert is_integer(first_answer)

    # When fork_session fails, branch_at returns the error
    :ok = Call.call(pid1, {:configure_test, :fork_result, {:error, :fork_failed}})
    assert {:error, :fork_failed} = Session.branch_at(session, first_answer)
    assert %{fork_calls: 1} = Call.state(pid1)

    # When fork_session succeeds, branch_at commits
    :ok = Call.call(pid1, {:configure_test, :fork_result, {:ok, "fork-2"}})
    assert {:ok, msg} = Session.branch_at(session, first_answer)
    assert msg =~ "Branched at turn #{first_answer}"
    assert %{fork_calls: 2} = Call.state(pid1)

    # Persist by stopping the session cleanly
    :ok = stop_supervised(:ext_session_1)

    # 5. Restore into a fresh session (starting on Native) when provider IS available
    {:ok, restored_session} =
      start_supervised(
        {Session,
         id: "fresh-session-#{System.unique_integer([:positive])}",
         provider_registry: registry,
         events_registry: events,
         session_store_dir: tmp_dir,
         persist?: true,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end},
        id: :ext_session_2
      )

    assert :ok = Session.load_session(restored_session, session_id)
    pid2 = active_provider_pid(restored_session)
    assert is_pid(pid2)
    assert %{session_id: ^session_id, model: "claude-haiku-4"} = Call.state(pid2)

    restored_snap = Call.state(restored_session).connection.published
    assert restored_snap.provider_id == "model_ext"
    assert restored_snap.provider_model_name == "claude-haiku-4"

    # 6. Restore when provider is UNAVAILABLE keeps history open with :unsupported status
    :ok =
      ProviderRegistry.report_status(
        registry,
        reporter,
        {:unavailable, :not_signed_in, "Sign in with model_ext CLI."}
      )

    {:ok, unavail_session} =
      start_supervised(
        {Session,
         id: "fresh-unavail-#{System.unique_integer([:positive])}",
         provider_registry: registry,
         events_registry: events,
         session_store_dir: tmp_dir,
         persist?: false,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end},
        id: :ext_session_3
      )

    assert :ok = Session.load_session(unavail_session, session_id)
    unavail_snap = Call.state(unavail_session).connection.published
    assert ConnectionSnapshot.status(unavail_snap) == :unsupported
    assert ConnectionSnapshot.resolution_message(unavail_snap) == "Sign in with model_ext CLI."
    assert [_first, _second | _rest] = Session.messages(unavail_session)
  end

  @tag :tmp_dir
  test "a new conversation restarts the external provider with the new session_id", %{
    tmp_dir: dir
  } do
    ctx = external_context()
    session = start_external_session(ctx, dir, :new_id_session)
    assert :ok = Session.set_provider(session, "model_ext")
    first = active_provider_pid(session)

    assert :ok = Session.new_session(session)

    second = active_provider_pid(session)
    assert second != first
    new_id = Session.session_id(session)
    assert %{session_id: ^new_id} = Call.state(second)
  end

  @tag :tmp_dir
  test "loading a native record replaces a running external provider", %{tmp_dir: dir} do
    ctx = external_context()

    source = start_external_session(ctx, dir, :native_record_session)
    native_id = Session.session_id(source)
    assert :ok = Session.set_provider(source, "model_ext")
    run_turn(source)
    :ok = stop_supervised(:native_record_session)

    # Rewrite the record as one Minga's native provider saved.
    {:ok, data} = MingaAgent.SessionStore.load(native_id, dir)
    data = %{data | provider_id: nil, model_name: "openai:gpt-4o", provider_name: "openai"}
    :ok = MingaAgent.SessionStore.save(data, dir)

    session = start_external_session(ctx, dir, :external_then_native)
    assert :ok = Session.set_provider(session, "model_ext", model: "claude-sonnet-4")
    external = active_provider_pid(session)
    ref = Process.monitor(external)

    assert :ok = Session.load_session(session, native_id)

    assert_receive {:DOWN, ^ref, :process, ^external, _reason}
    assert Call.state(session).provider.id == "native"
    assert Session.metadata(session).provider_id == nil
  end

  @tag :tmp_dir
  test "saving a restore whose external provider is unavailable keeps its provider_id", %{
    tmp_dir: dir
  } do
    ctx = external_context()
    original = start_external_session(ctx, dir, :original_session)
    id = Session.session_id(original)
    assert :ok = Session.set_provider(original, "model_ext", model: "claude-sonnet-4")
    run_turn(original)
    :ok = stop_supervised(:original_session)

    :ok =
      ProviderRegistry.report_status(
        ctx.registry,
        ctx.reporter,
        {:unavailable, :not_signed_in, "Sign in."}
      )

    unavailable = start_external_session(ctx, dir, :unavailable_session)
    assert :ok = Session.load_session(unavailable, id)
    send(unavailable, :save_session)
    _ = Call.state(unavailable)
    :ok = stop_supervised(:unavailable_session)

    assert {:ok, %{provider_id: "model_ext", model_name: "claude-sonnet-4"}} =
             MingaAgent.SessionStore.load(id, dir)
  end

  @tag :tmp_dir
  test "an external provider refuses to branch from an earlier answer", %{tmp_dir: dir} do
    ctx = external_context()
    session = start_external_session(ctx, dir, :earlier_branch_session)
    assert :ok = Session.set_provider(session, "model_ext")
    run_turn(session)
    run_turn(session)
    messages = Session.messages(session)
    first_answer = Enum.find_index(messages, &match?({:assistant, _text}, &1))

    assert {:error, "Model Ext can't branch from an earlier message." <> _} =
             Session.branch_at(session, first_answer)

    assert Session.messages(session) == messages
    assert %{fork_calls: 0} = Call.state(active_provider_pid(session))
  end

  @tag :tmp_dir
  test "a saved-branch switch leaves an external provider on its current conversation", %{
    tmp_dir: dir
  } do
    ctx = external_context(id: "test")
    session = start_external_session(ctx, dir, :external_branch_source)
    assert :ok = Session.set_provider(session, "test")
    run_turn(session)
    latest_answer = Enum.find_index(Session.messages(session), &match?({:assistant, _text}, &1))
    assert {:ok, "Branched at turn " <> _} = Session.branch_at(session, latest_answer)
    run_turn(session, "Only on the active branch")

    messages = Session.messages(session)

    reason =
      "This provider can't switch to a saved branch. The current conversation is unchanged."

    assert {:error, ^reason} = Session.branch_leaving(session, {:branch, 1})
    assert {:error, ^reason} = Session.switch_branch(session, 1, summarize: true)
    assert Session.messages(session) == messages

    id = Session.session_id(session)
    :ok = stop_supervised(:external_branch_source)

    :ok =
      ProviderRegistry.report_status(
        ctx.registry,
        ctx.reporter,
        {:unavailable, :not_signed_in, "Sign in."}
      )

    reopened = start_external_session(ctx, dir, :external_branch_reopened)
    assert :ok = Session.load_session(reopened, id)
    assert {:user, "Only on the active branch"} in Session.messages(reopened)
    assert {:error, ^reason} = Session.switch_branch(reopened, 1)
    assert {:user, "Only on the active branch"} in Session.messages(reopened)
  end

  @tag :tmp_dir
  test "external provider with :images capability projects provider_images? and accepts draft images",
       %{tmp_dir: dir} do
    alias MingaAgent.DraftImages
    alias MingaAgent.DraftSnapshot
    alias MingaAgent.SessionStore

    ctx = external_context(capabilities: [:streaming, :images])
    session = start_external_session(ctx, dir, :images_ext_session)
    :ok = Session.subscribe(session)

    assert :ok = Session.set_provider(session, "model_ext")

    assert_receive {:agent_event, ^session,
                    {:connection_changed, %ConnectionSnapshot{provider_id: "model_ext"} = snap}}

    assert snap.provider_images? == true
    assert ConnectionSnapshot.images?(snap)

    session_id = Call.state(session).session_id
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
    text = "describe " <> DraftImages.marker(1)
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, paste_blocks: [], attachments: []}

    assert {:ok, 1, {:images, [{1, _image}]}} =
             SessionStore.attach_images(
               session_id,
               0,
               draft,
               [
                 %{
                   object_id: 1,
                   number: 1,
                   name: "shot.png",
                   media_type: "image/png",
                   bytes: png
                 }
               ],
               dir,
               []
             )

    assert :ok = Session.send_prompt(session, text)
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  @tag :tmp_dir
  test "external provider without :images capability rejects draft images", %{tmp_dir: dir} do
    alias MingaAgent.DraftImages
    alias MingaAgent.DraftSnapshot
    alias MingaAgent.SessionStore

    ctx = external_context(capabilities: [:streaming])
    session = start_external_session(ctx, dir, :no_images_ext_session)
    :ok = Session.subscribe(session)

    assert :ok = Session.set_provider(session, "model_ext")

    assert_receive {:agent_event, ^session,
                    {:connection_changed, %ConnectionSnapshot{provider_id: "model_ext"} = snap}}

    assert snap.provider_images? == false
    refute ConnectionSnapshot.images?(snap)

    session_id = Call.state(session).session_id
    png = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>
    text = "describe " <> DraftImages.marker(1)
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, paste_blocks: [], attachments: []}

    assert {:ok, 1, {:images, [{1, _image}]}} =
             SessionStore.attach_images(
               session_id,
               0,
               draft,
               [
                 %{
                   object_id: 1,
                   number: 1,
                   name: "shot.png",
                   media_type: "image/png",
                   bytes: png
                 }
               ],
               dir,
               []
             )

    assert {:error, {:images_unsupported, 1}} = Session.send_prompt(session, text)
  end

  @tag :tmp_dir
  test "replacing an external provider registration refreshes :images capability without an explicit model",
       %{tmp_dir: dir} do
    alias ReqLLM.Message.ContentPart

    ctx = external_context(capabilities: [:streaming])
    session = start_external_session(ctx, dir, :refresh_caps_ext_session)
    :ok = Session.subscribe(session)

    assert :ok = Session.set_provider(session, "model_ext")

    assert_receive {:agent_event, ^session,
                    {:connection_changed, %ConnectionSnapshot{provider_id: "model_ext"} = snap}}

    assert snap.provider_images? == false

    image_parts = [
      ContentPart.text("inspect this"),
      ContentPart.image(<<137, 80, 78, 71>>, "image/png")
    ]

    assert {:error, {:images_unsupported, 1}} = Session.send_prompt(session, image_parts)

    # Replace registration adding :images
    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(ctx.registry,
        id: "model_ext",
        source: :config,
        module: ModelAndForkExternalProvider,
        display_name: "Model Ext",
        capabilities: [:streaming, :images]
      )

    :ok = ProviderRegistry.report_status(ctx.registry, reporter, {:ready, "signed in"})

    assert_receive {:agent_event, ^session,
                    {:connection_changed,
                     %ConnectionSnapshot{provider_id: "model_ext", provider_images?: true}}}

    assert :ok = Session.send_prompt(session, image_parts)
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    # Replace registration removing :images
    {:ok, reporter2} =
      ProviderRegistry.register_with_reporter(ctx.registry,
        id: "model_ext",
        source: :config,
        module: ModelAndForkExternalProvider,
        display_name: "Model Ext",
        capabilities: [:streaming]
      )

    :ok = ProviderRegistry.report_status(ctx.registry, reporter2, {:ready, "signed in"})

    assert_receive {:agent_event, ^session,
                    {:connection_changed,
                     %ConnectionSnapshot{provider_id: "model_ext", provider_images?: false}}}

    assert {:error, {:images_unsupported, 1}} = Session.send_prompt(session, image_parts)
  end

  defp external_context(extra_spec \\ []) do
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    registry = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(
        registry,
        Keyword.merge(
          [
            id: "model_ext",
            source: :config,
            module: ModelAndForkExternalProvider,
            display_name: "Model Ext"
          ],
          extra_spec
        )
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})
    %{events: events, registry: registry, reporter: reporter}
  end

  defp run_turn(session, prompt \\ "Hello") do
    :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  defp start_external_session(ctx, dir, child_id, extra \\ []) do
    start_supervised!(
      {Session,
       extra ++
         [
           provider_registry: ctx.registry,
           events_registry: ctx.events,
           session_store_dir: dir,
           persist?: true,
           start_job_owner?: false,
           hooks_enabled?: false,
           credentials_configured_fn: fn -> false end,
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end
         ]},
      id: child_id
    )
  end

  defp active_provider_pid(session) do
    session |> Call.state() |> Map.fetch!(:provider) |> ProviderLifecycle.pid()
  end
end
