defmodule MingaAgent.SessionChildAgentsTest do
  # Child agents are real managed Sessions started through a SessionManager, so the test owns named processes.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.AgentSessionStart
  alias Minga.Test.HandledObserver
  alias Minga.Test.ReceiveTrace
  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.ArtifactSupervisor
  alias MingaAgent.Credentials
  alias MingaAgent.Event
  alias MingaAgent.OAuth
  alias MingaAgent.Providers.Native
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent.{Handle, Launch, LaunchCustody}
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tools
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.State.{AgentConnection, Conversations}
  alias ReqLLM.StreamChunk
  alias ReqLLM.StreamResponse.MetadataHandle

  @model "openai:gpt-6.1-sol"

  setup_all do
    assert [_ | _] = LLMDB.models()
    :ok
  end

  setup do
    dir = Minga.Test.TempDir.create!()
    suffix = System.unique_integer([:positive])
    events = :"child_agent_events_#{suffix}"
    options = :"child_agent_options_#{suffix}"
    tools = :"child_agent_tools_#{suffix}"
    start_supervised!({Registry, name: events, keys: :duplicate})
    start_supervised!({Options, name: options, events_registry: events})
    assert {:ok, :none} = Options.set(options, :agent_tool_approval, :none)
    start_supervised!({ToolRegistry, name: tools})

    for spec <- Tools.specs(),
        spec.name in ~w(task task_wait task_inspect task_message task_stop read_file git_stage git_commit) do
      assert :ok = ToolRegistry.register(tools, spec)
    end

    oauth_path = Path.join(dir, "credentials/oauth.json")

    assert :ok =
             OAuth.write_oauth_file(
               %{
                 access: "fixture-access",
                 refresh: "fixture-refresh",
                 expires: System.system_time(:millisecond) + 3_600_000,
                 account_id: "fixture-account"
               },
               oauth_path
             )

    credential_opts = [
      config_dir: Path.dirname(oauth_path),
      oauth_path: oauth_path,
      env: Map.new(Credentials.known_providers(), &{Credentials.env_var_for(&1), nil})
    ]

    resolver_opts =
      [model_id: "gpt-6.1-sol"]
      |> ModelSelectionFixture.resolver_opts()
      |> Keyword.delete(:credential_snapshot)

    provider_opts = [
      model: @model,
      model_resolver_opts: resolver_opts,
      config: %MingaAgent.Config{tool_approval: :none},
      credential_opts: credential_opts,
      skip_api_key_env: true,
      tool_registry: tools,
      max_retries: 0
    ]

    artifact_opts = [
      name: nil,
      root: Path.join(dir, "artifacts"),
      quota: :"child_agent_artifact_quota_#{suffix}",
      registry: :"child_agent_artifact_registry_#{suffix}",
      store_supervisor: :"child_agent_artifact_stores_#{suffix}"
    ]

    start_supervised!({ArtifactSupervisor, artifact_opts})
    {:ok, artifact_runtime} = ArtifactSupervisor.runtime(artifact_opts)

    sessions =
      start_supervised!(
        {DynamicSupervisor, name: :"child_agent_sessions_#{suffix}", strategy: :one_for_one},
        id: :sessions
      )

    hosted =
      start_supervised!(
        {DynamicSupervisor, name: :"child_agent_hosted_#{suffix}", strategy: :one_for_one},
        id: :hosted
      )

    runners =
      start_supervised!(
        {DynamicSupervisor, name: :"child_agent_runners_#{suffix}", strategy: :one_for_one},
        id: :runners
      )

    root = Path.join(dir, "project")
    File.mkdir_p!(root)

    owner = self()

    child_client = fn model, messages, opts ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts),
           do: child_turn(owner, model, messages)
    end

    manager =
      start_supervised!(
        {SessionManager,
         name: :"child_agent_manager_#{suffix}",
         session_supervisor: sessions,
         hosted_session_supervisor: hosted,
         background_provider_opts:
           Keyword.merge(provider_opts, llm_client: child_client, project_root: root)}
      )

    %{
      root: root,
      store_dir: Path.join(dir, "sessions"),
      options: options,
      tools: tools,
      manager: manager,
      runners: runners,
      artifact_runtime: artifact_runtime,
      provider_opts: provider_opts
    }
  end

  test "a parent spawns two children, keeps working, and receives both results as messages",
       ctx do
    parent = start_parent(ctx, spawn_call([{"left", nil}, {"right", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")

    turns = await_children(["left", "right"])

    # The spawn returned at once: the parent's next model call sees the ids while both children still work.
    assert_receive {:parent_request, after_spawn}
    assert tool_result_text(after_spawn) =~ "agent-1 (task, running): left"
    assert tool_result_text(after_spawn) =~ "agent-2 (task, running): right"
    await_idle(parent)

    send(turns["left"], {:answer, "left result"})
    assert_receive {:parent_request, first_notice}
    assert [notice] = Enum.filter(first_notice, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "Agent agent-1 (task: left) finished."
    assert notice_text(notice) =~ "left result"
    await_idle(parent)

    send(turns["right"], {:answer, "right result"})
    assert_receive {:parent_request, second_notice}
    assert [_, latest] = Enum.filter(second_notice, &JobNotice.notice?/1)
    assert notice_text(latest) =~ "Agent agent-2 (task: right) finished."
    assert notice_text(latest) =~ "right result"
    await_idle(parent)

    assert [
             %Record{id: "agent-1", status: {:ended, :completed}, notice: :delivered},
             %Record{id: "agent-2", status: {:ended, :completed}, notice: :delivered}
           ] = Session.children(parent)
  end

  test "a child cannot spawn children: its spawn tools are hidden and the session refuses", ctx do
    parent = start_parent(ctx, spawn_call([{"only", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"only" => turn} = await_children(["only"])

    {:ok, %Record{session_id: session_id}} = Session.child(parent, "agent-1")
    assert {:ok, child} = SessionManager.get_session(ctx.manager, session_id)

    tool_names = child |> Session.get_provider() |> Native.tools() |> Enum.map(& &1.name)
    assert "read_file" in tool_names
    refute Enum.any?(tool_names, &String.starts_with?(&1, "task"))

    assert {:error, :child_cannot_spawn} =
             Session.spawn_children(child, "ctx", [%{agent: :task, task: "grandchild"}])

    send(turn, {:answer, "done"})
  end

  test "a reviewer that never returns a valid result after three reminders is reported failed",
       ctx do
    parent = start_parent(ctx, spawn_call([{"review the diff", "reviewer"}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"review the diff" => first} = await_children(["review the diff"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    send(first, {:answer, "Looks fine to me."})

    for _reminder <- 1..3 do
      assert_receive {:child_request, turn, prompt}
      assert prompt =~ "not a valid review result"
      send(turn, {:answer, "Still just prose."})
    end

    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "Agent agent-1 (reviewer: review the diff) failed."
    assert notice_text(notice) =~ "did not return a valid result after 3 reminders"
    refute_received {:child_request, _turn, _prompt}
    assert {:ok, %Record{status: {:ended, :failed}}} = Session.child(parent, "agent-1")
  end

  test "a reviewer's valid result reaches the parent as canonical JSON", ctx do
    parent = start_parent(ctx, spawn_call([{"review the diff", "reviewer"}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"review the diff" => turn} = await_children(["review the diff"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    send(
      turn,
      {:answer,
       ~s(```json\n{"overall_correctness": "incorrect", "explanation": "The loop never ends.", "confidence": 0.8, "findings": [{"title": "Stop the loop", "body": "It spins forever.", "priority": 1}]}\n```)}
    )

    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ ~s("overall_correctness":"incorrect")
    assert notice_text(notice) =~ ~s("priority":"P1")
  end

  test "a stopped child keeps its session and answers a follow-up", ctx do
    parent = start_parent(ctx, spawn_call([{"slow work", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"slow work" => _turn} = await_children(["slow work"])
    {:ok, %Record{session_id: session_id}} = Session.child(parent, "agent-1")
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    assert {:ok, child} = SessionManager.get_session(ctx.manager, session_id)
    target = Session.editor_snapshot(child).stop_target
    assert :ok = Session.stop_child(parent, {"agent-1", child}, target)
    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "Agent agent-1 (task: slow work) was stopped."
    assert {:ok, %Record{status: {:ended, :cancelled}}} = Session.child(parent, "agent-1")
    await_idle(parent)

    assert :ok = Session.message_child(parent, {"agent-1", child}, "please finish now")
    assert_receive {:child_request, turn, "please finish now"}
    current = Session.editor_snapshot(child).stop_target
    assert {^session_id, _request} = current
    refute target == current

    assert :ok = Session.stop_child(parent, {"agent-1", child}, target)
    {:ok, %Record{runner: runner}} = Session.child(parent, "agent-1")
    _barrier = :sys.get_state(runner)
    assert Session.editor_snapshot(child).stop_target == current
    send(turn, {:answer, "finished after the follow-up"})

    assert_receive {:parent_request, messages}

    assert [_stopped, followed_up] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(followed_up) =~ "finished after the follow-up"

    assert {:ok, %Record{status: {:ended, :completed}, session_id: ^session_id}} =
             Session.child(parent, "agent-1")
  end

  test "waiting returns the results and consumes their notices", ctx do
    parent = start_parent(ctx, spawn_call([{"quick", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"quick" => turn} = await_children(["quick"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    waiter = Task.async(fn -> Session.await_children(parent, [], 5_000) end)

    # The wait must be registered before the child ends, so the wait, not a notice, receives the result.
    await_waiter(parent)
    send(turn, {:answer, "quick result"})

    assert {:ok, %{timed_out?: false, records: [%Record{id: "agent-1", output: "quick result"}]}} =
             Task.await(waiter, wait_timeout())

    assert {:ok, %Record{notice: :delivered}} = Session.child(parent, "agent-1")
  end

  test "a wait whose caller died consumes nothing, so the result still arrives as a notice",
       ctx do
    parent = start_parent(ctx, spawn_call([{"abandoned", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"abandoned" => turn} = await_children(["abandoned"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    # An aborted turn kills the tool worker that is blocked in the wait.
    caller = spawn(fn -> Session.await_children(parent, [], 60_000) end)
    await_waiter(parent)
    ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

    send(turn, {:answer, "result nobody waited for"})
    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "result nobody waited for"
  end

  test "a stale child settled report from an earlier run cannot settle a follow-up run", ctx do
    parent = start_parent(ctx, spawn_call([{"two passes", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"two passes" => turn1} = await_children(["two passes"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    send(turn1, {:answer, "pass 1 done"})
    assert_receive {:parent_request, _first_notice}
    await_idle(parent)

    {:ok, %Record{runner: old_runner, session_id: child_session_id}} =
      Session.child(parent, "agent-1")

    old_key = child_run_key(parent, old_runner)
    assert {:ok, child} = SessionManager.get_session(ctx.manager, child_session_id)
    assert :ok = Session.message_child(parent, {"agent-1", child}, "second pass")
    assert_receive {:child_request, turn2, "second pass"}
    {:ok, %Record{runner: runner, run_seq: run2_seq}} = Session.child(parent, "agent-1")
    assert run2_seq > 1

    new_key = child_run_key(parent, runner)
    refute new_key == old_key

    send(
      parent,
      {:child_agent_event, "agent-1", runner, new_key, {:settled, :completed, "stale", 1}}
    )

    send(
      parent,
      {:child_agent_event, "agent-1", runner, old_key, {:settled, :completed, "stale", run2_seq}}
    )

    assert {:ok, %Record{status: :running, output: "pass 1 done"}} =
             Session.child(parent, "agent-1")

    refute_receive {:agent_event, ^parent, {:child_agent_settled, _, _, "stale"}}, 50

    send(turn2, {:answer, "pass 2 done"})
    assert_receive {:parent_request, messages}
    assert [_first, second] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(second) =~ "pass 2 done"

    assert {:ok, %Record{status: {:ended, :completed}, output: "pass 2 done"}} =
             Session.child(parent, "agent-1")
  end

  test "/clear opens a separate conversation while the old child reports only to its own parent",
       ctx do
    parent = start_parent(ctx, spawn_call([{"keep working", nil}]))
    parent_id = Session.session_id(parent)
    assert :ok = Session.send_prompt(parent, "old conversation")
    %{"keep working" => turn} = await_children(["keep working"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    %Record{id: id, session_id: child_id} = await_started_child(parent, "agent-1")
    assert {:ok, child} = SessionManager.get_session(ctx.manager, child_id)

    owner = self()

    fresh_client = fn model, messages, _opts ->
      send(owner, {:fresh_request, messages})
      stream(model, [StreamChunk.text("unexpected turn in the fresh conversation")], :stop)
    end

    assert {:ok, @model} = Options.set(ctx.options, :agent_model, @model)

    connection =
      AgentConnection.new(Native, Keyword.put(ctx.provider_opts, :llm_client, fresh_client))

    state =
      []
      |> ScopedInputHelpers.base_state()
      |> ScopedInputHelpers.mount_conversation(parent, parent_id)
      |> put_in([Access.key!(:interaction), Access.key!(:options_server)], ctx.options)
      |> Map.put(:agent_connection, %{connection | session_manager: ctx.manager})

    assert Conversations.session(state) == parent

    assert {:ok, opened} = SlashCommand.execute(state, "/clear")
    opened = AgentSessionStart.settle(opened, wait_timeout())
    fresh = Conversations.session(opened)
    assert is_pid(fresh) and fresh != parent
    assert is_pid(Session.get_provider(fresh))
    fresh_id = Session.session_id(fresh)
    assert Conversations.focused_id(opened) == fresh_id
    refute fresh_id == parent_id
    assert Session.session_id(parent) == parent_id
    assert {:ok, ^child} = SessionManager.get_session(ctx.manager, child_id)
    assert {:ok, %Record{status: :running}} = Session.child(parent, id)
    fresh_transcript = Session.messages(fresh)

    send(turn, {:answer, "only for the old conversation"})

    assert_receive {:agent_event, ^parent,
                    {:child_agent_settled, ^child_id, :completed, "only for the old conversation"}}

    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "only for the old conversation"
    await_idle(parent)

    assert {:ok, %Record{status: {:ended, :completed}, output: "only for the old conversation"}} =
             Session.child(parent, id)

    assert Session.status(fresh) == :idle
    assert Session.children(fresh) == []
    assert Session.messages(fresh) == fresh_transcript
    refute_received {:agent_event, ^fresh, {:child_agent_settled, _, _, _}}
    refute_received {:fresh_request, _messages}
  end

  test "new_session retires running children and their waiters even when the next child reuses the id and run sequence",
       ctx do
    Minga.Events.subscribe(:agent_session_stopped)
    parent = start_parent(ctx, spawn_call([{"old work", nil}]))
    assert :ok = Session.send_prompt(parent, "old conversation")
    await_children(["old work"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    %Record{id: id, runner: old_runner, run_seq: seq} =
      old = await_started_child(parent, "agent-1")

    old_processes = monitor_child(ctx.manager, old)
    old_session_id = old.session_id
    old_run_key = child_run_key(parent, old_runner)
    waiter = Task.async(fn -> Session.await_children(parent, [id], 60_000) end)
    %{key: old_wait_key, timer: old_wait_timer} = await_waiter(parent)

    assert :ok = Session.new_session(parent)
    assert [] = Session.children(parent)

    assert {:error, :conversation_replaced} = Task.await(waiter, wait_timeout())

    refute Process.read_timer(old_wait_timer)
    assert_child_stopped(old_processes)
    assert_receive {:minga_event, :agent_session_stopped, %{session_id: ^old_session_id}}

    assert {:ok, [%Record{id: ^id, run_seq: ^seq, runner: new_runner}]} =
             Session.spawn_children(parent, "shared background", [
               %{agent: :task, task: "new work"}
             ])

    refute new_runner == old_runner
    %{"new work" => turn} = await_children(["new work"])
    %Record{session_id: new_id} = await_started_child(parent, id)

    request = :gen_server.send_request(parent, {:await_children, [id], 60_000})
    await_waiter(parent)
    transcript = Session.messages(parent)

    send(parent, {:child_wait_timeout, old_wait_key})

    send(
      parent,
      {:child_agent_event, id, old_runner, old_run_key, {:settled, :completed, "old result", seq}}
    )

    send(
      parent,
      {:child_agent_event, id, new_runner, old_run_key, {:settled, :completed, "old result", seq}}
    )

    assert {:ok, %Record{status: :running, output: nil}} = Session.child(parent, id)
    assert :timeout = :gen_server.wait_response(request, 0)
    assert Session.status(parent) == :idle
    assert Session.messages(parent) == transcript
    refute_received {:agent_event, ^parent, {:child_agent_settled, _, _, "old result"}}
    refute_received {:parent_request, _messages}

    send(turn, {:answer, "new result"})

    assert {:reply, {:ok, %{records: [%Record{output: "new result"}], timed_out?: false}}} =
             :gen_server.wait_response(request, wait_timeout())

    assert_receive {:agent_event, ^parent,
                    {:child_agent_settled, ^new_id, :completed, "new result"}}

    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "new result"
    await_idle(parent)

    send(
      parent,
      {:child_agent_event, id, old_runner, old_run_key, {:steer_missed, "old follow-up"}}
    )

    new_key = child_run_key(parent, new_runner)

    send(
      parent,
      {:child_agent_event, id, new_runner, new_key, {:settled, :completed, "duplicate", seq}}
    )

    assert {:ok, %Record{status: {:ended, :completed}, output: "new result"}} =
             Session.child(parent, id)

    refute_received {:agent_event, ^parent, {:child_agent_settled, _, _, "duplicate"}}
  end

  test "a model's blocked task_wait is retired with its old conversation", ctx do
    parent = start_parent(ctx, {"task_wait", %{"ids" => ["agent-1"], "timeout_seconds" => 60}})

    assert {:ok, [%Record{id: "agent-1"}]} =
             GenServer.call(parent, spawn_request("blocked child"))

    await_children(["blocked child"])

    assert :ok = Session.send_prompt(parent, "wait for the child")
    %{from: {worker, _}, timer: timer} = await_waiter(parent)
    ref = Process.monitor(worker)

    assert :ok = Session.new_session(parent)

    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
    refute Process.read_timer(timer)
    assert [] = Session.children(parent)
    assert Session.status(parent) == :idle
    refute_received {:parent_request, _messages}
  end

  test "a prompt authorization timeout settles the owned child without dispatching it", ctx do
    parent = start_parent(ctx, nil)
    gate = hold_child_prompt(parent)

    assert {:ok, [%Record{id: id, runner: runner, run_seq: seq}]} =
             GenServer.call(parent, spawn_request("never prompted"))

    assert_receive {:child_prompt_held, ^runner}
    waiter = :gen_server.send_request(parent, {:await_children, [id], 60_000})

    try do
      # Session is still alive and owns the run, but cannot answer the runner's authorization call.
      ReceiveTrace.await_queued(parent, fn
        {:child_agent_event, ^id, ^runner, _run_key, {:settled, :failed, _message, ^seq}} -> true
        _other -> false
      end)
    after
      send(parent, gate)
    end

    assert {:reply,
            {:ok, %{records: [%Record{status: {:ended, :failed}} = failed], timed_out?: false}}} =
             :gen_server.wait_response(waiter, wait_timeout())

    assert failed.output =~ "parent session did not respond"
    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "parent session did not respond"
    refute_received {:child_request, _worker, _prompt}
  end

  test "new_session makes the late provider response to an old child notice inert", ctx do
    parent = start_parent(ctx, spawn_call([{"wake the parent", nil}]), hold_notices?: true)
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"wake the parent" => turn} = await_children(["wake the parent"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    send(turn, {:answer, "start a notice turn"})
    assert_receive {:held_parent_notice, messages}
    assert Enum.any?(messages, &JobNotice.notice?/1)
    %{stop_target: {_session_id, request_id}} = Session.editor_snapshot(parent)

    assert :ok = Session.new_session(parent)
    transcript = Session.messages(parent)

    send(
      parent,
      {:agent_provider_event, request_id, %Event.TextDelta{delta: "late notice reply"}}
    )

    assert Session.messages(parent) == transcript
    assert Session.status(parent) == :idle
    refute_received {:agent_event, ^parent, {:text_delta, "late notice reply"}}
  end

  test "loading a saved conversation reaps both working children and finished children kept for follow-ups",
       ctx do
    saved = start_parent(ctx, nil, persist?: true)
    saved_id = Session.session_id(saved)
    assert :ok = Session.send_prompt(saved, "saved conversation")
    assert_receive {:parent_request, _saved_request}
    await_idle(saved)

    parent = start_parent(ctx, spawn_call([{"finished", nil}, {"working", nil}]))
    assert :ok = Session.send_prompt(parent, "old conversation")
    turns = await_children(["finished", "working"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    send(turns["finished"], {:answer, "ready for a follow-up"})
    assert_receive {:parent_request, _finished_notice}
    await_idle(parent)

    assert [%Record{status: {:ended, :completed}} = finished, %Record{status: :running} = working] =
             Session.children(parent)

    processes = Enum.map([finished, working], &monitor_child(ctx.manager, &1))
    old_run_key = child_run_key(parent, working.runner)
    waiter = :gen_server.send_request(parent, {:await_children, [working.id], 60_000})
    await_waiter(parent)

    # The target is still open. A rejected load must not retire the source's children or wait.
    assert {:error, :session_id_in_use} = Session.load_session(parent, saved_id)
    assert [^finished, ^working] = Session.children(parent)
    assert :timeout = :gen_server.wait_response(waiter, 0)
    assert :ok = SessionManager.stop_session(ctx.manager, saved_id)

    assert :ok = Session.load_session(parent, saved_id)

    assert {:reply, {:error, :conversation_replaced}} =
             :gen_server.wait_response(waiter, wait_timeout())

    assert {:user, "saved conversation"} in Session.messages(parent)
    refute {:user, "old conversation"} in Session.messages(parent)
    assert [] = Session.children(parent)
    Enum.each(processes, &assert_child_stopped/1)

    transcript = Session.messages(parent)
    late = {:settled, :completed, "late load result", working.run_seq}
    send(parent, {:child_agent_event, working.id, working.runner, old_run_key, late})
    assert Session.status(parent) == :idle
    assert Session.messages(parent) == transcript
    refute_received {:agent_event, ^parent, {:child_agent_settled, _, _, "late load result"}}
    refute_received {:parent_request, _messages}
  end

  test "approved child Git mutations hold custody through actual tool dispatch", ctx do
    Minga.Test.RealGit.use!()
    Minga.Test.SandboxEnabled.use!()
    git!(ctx.root, ["init", "-q", "--template="])
    git!(ctx.root, ["config", "core.hooksPath", ".git/hooks"])
    git!(ctx.root, ["config", "user.email", "tool-test@example.invalid"])
    git!(ctx.root, ["config", "user.name", "Tool Test"])
    git!(ctx.root, ["config", "commit.gpgsign", "false"])
    git!(ctx.root, ["commit", "-qm", "Initial", "--allow-empty"])
    base = git!(ctx.root, ["rev-parse", "HEAD"])
    File.write!(Path.join(ctx.root, "change"), "staged by the agent")
    gate = Path.join(ctx.root, "commit_wait")
    assert {"", 0} = System.cmd("mkfifo", [gate])
    hook = Path.join(ctx.root, ".git/hooks/pre-commit")
    File.mkdir_p!(Path.dirname(hook))
    File.write!(hook, "#!/bin/sh\nIFS= read -r token < commit_wait\n")
    File.chmod!(hook, 0o700)

    %{session_id: child_id, pid: child} = published_native_child(ctx, "stage and commit")
    assert Session.source_project_root(child) == ctx.root
    assert :ok = Session.send_prompt(child, "stage and commit")
    assert_receive {:child_request, tool_turn, "stage and commit"}

    send(tool_turn, {:git_tool, "git_stage", %{"paths" => ["change"]}})
    assert_receive {:child_request, commit_turn, _}

    assert Enum.find_value(Session.messages(child), fn
             {:tool_call, %{name: "git_stage", result: result}} -> result
             _message -> nil
           end) == "Staged 1 file(s): change"

    assert git!(ctx.root, ["diff", "--cached", "--name-only"]) == "change\n"

    send(commit_turn, {:git_tool, "git_commit", %{"message" => "Authorized child commit"}})

    assert observer =
             HandledObserver.await(LaunchCustody, fn state ->
               state.launches
               |> Map.values()
               |> Enum.find_value(fn
                 %{child: {^child, _}, os_writers: writers} ->
                   Enum.find_value(writers, fn
                     {_receipt, %{source: {:git_tool, _, _}, group: %{observer: observer}}} ->
                       observer

                     _unrelated ->
                       nil
                   end)

                 _other ->
                   nil
               end)
             end)

    assert :erlang.suspend_process(observer)
    ordinary_stop = Process.monitor(child)

    try do
      assert :ok = SessionManager.stop_session(ctx.manager, child_id)
      assert_receive {:DOWN, ^ordinary_stop, :process, ^child, _reason}
      owner = self()

      assert {:ok, %{draining?: true}} =
               SessionManager.drain(ctx.manager,
                 stop_fun: fn -> send(owner, :git_cleanup_settled) end
               )

      refute_received :git_cleanup_settled
      assert git!(ctx.root, ["rev-parse", "HEAD"]) == base
    after
      :erlang.resume_process(observer)
    end

    assert_receive :git_cleanup_settled
    assert git!(ctx.root, ["diff", "--cached", "--name-only"]) == "change\n"
  end

  defp git!(dir, args) do
    assert {output, 0} =
             System.cmd("git", ["-c", "commit.gpgsign=false" | args],
               cd: dir,
               stderr_to_stdout: true,
               env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]
             )

    output
  end

  test "saved load installs the effect authority of the staged Native child provider", ctx do
    saved = start_parent(ctx, nil, persist?: true)
    saved_id = Session.session_id(saved)
    assert :ok = Session.send_prompt(saved, "saved model")
    assert_receive {:parent_request, _}
    await_idle(saved)
    assert :ok = SessionManager.stop_session(ctx.manager, saved_id)

    %{pid: child} = published_native_child(ctx, "restore saved model")

    # Enter the detached lifecycle without scheduling a retry that could race the staged start.
    previous = Session.get_provider(child)

    :sys.replace_state(child, fn state ->
      {:stop_provider, stopping, ^previous, _monitor, _timer} =
        ProviderLifecycle.stop(state.provider)

      %{state | provider: stopping}
    end)

    :ok = GenServer.stop(previous)

    HandledObserver.await(child, fn state ->
      ProviderLifecycle.phase(state.provider) == :stopped
    end)

    assert :ok = Session.load_session(child, saved_id)
    assert {:user, "saved model"} in Session.messages(child)
    current = Session.get_provider(child)
    assert is_pid(current) and current != previous

    owner = self()
    writer = spawn_link(fn -> receive do: (:done -> :ok) end)

    try do
      :sys.replace_state(current, fn native ->
        {admission, provider_key} = native.runner_effect_authority

        send(
          owner,
          {:effect_registration,
           LaunchCustody.register_effect_workers(admission, provider_key, [writer])}
        )

        native
      end)

      assert_receive {:effect_registration, :ok}
    after
      send(writer, :done)
    end
  end

  defp published_native_child(ctx, task) do
    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(Launch.new(self(), "agent-1", 1),
               session_manager: ctx.manager,
               task: task,
               worktree?: false,
               session_opts: [
                 provider: Native,
                 model_name: @model,
                 session_store_dir: ctx.store_dir,
                 options_server: ctx.options,
                 artifact_runtime: ctx.artifact_runtime
               ]
             )

    handle =
      Handle.new(
        session_id: info.session_id,
        pid: info.pid,
        parent_pid: self(),
        task: task,
        child_id: "agent-1"
      )

    tag = make_ref()
    assert :ok = SessionManager.ready_runner_child(receipt, handle, tag)
    assert_receive {:runner_child_ready, ^receipt, ^tag, {:ok, authority}}
    assert :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}
    assert :ok = SessionManager.acknowledge_runner_child(receipt, authority, tag)
    info
  end

  test "MCP Clear keeps children on a failed write and retires them once history clears", ctx do
    fail_write = :atomics.new(1, [])

    injector = fn
      :before_session_snapshot_rename ->
        if :atomics.get(fail_write, 1) == 1, do: {:error, :reject_clear}, else: :ok

      _point ->
        :ok
    end

    parent =
      start_parent(ctx, spawn_call([{"working", nil}]),
        persist?: true,
        session_store_fault_injector: injector
      )

    id = Session.session_id(parent)
    assert :ok = Session.send_prompt(parent, "keep until clear commits")
    await_children(["working"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    child = await_started_child(parent, "agent-1")
    processes = monitor_child(ctx.manager, child)
    waiter = :gen_server.send_request(parent, {:await_children, [child.id], 60_000})
    await_waiter(parent)

    :atomics.put(fail_write, 1, 1)
    request = Session.request_clear_mcp_session(parent, id)

    assert {:reply, {:error, {:conversation_persistence_failed, _reason}}} =
             :gen_server.wait_response(request, wait_timeout())

    assert [^child] = Session.children(parent)
    assert {:user, "keep until clear commits"} in Session.messages(parent)
    assert :timeout = :gen_server.wait_response(waiter, 0)

    :atomics.put(fail_write, 1, 0)
    request = Session.request_clear_mcp_session(parent, id)
    assert {:reply, :ok} = :gen_server.wait_response(request, wait_timeout())

    assert {:reply, {:error, :conversation_replaced}} =
             :gen_server.wait_response(waiter, wait_timeout())

    assert Session.session_id(parent) == id
    assert [] = Session.children(parent)
    refute {:user, "keep until clear commits"} in Session.messages(parent)
    assert_child_stopped(processes)
  end

  test "an admitted task tool queued behind new_session cannot launch in the replacement", ctx do
    hold_task_tool(ctx.tools)
    parent = start_parent(ctx, spawn_call([{"held work", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate old work")
    assert_receive {:task_worker_held, worker}

    request =
      with_suspended(parent, fn ->
        request = :gen_server.send_request(parent, :new_session)
        send(worker, :launch_child)

        ReceiveTrace.await_queued(parent, fn
          {:"$gen_call", {^worker, _}, {:child_tool, %Invocation{name: "task"}, {:spawn, _, _}}} ->
            true

          _other ->
            false
        end)

        request
      end)

    assert {:reply, :ok} = :gen_server.wait_response(request, wait_timeout())
    assert [] = Session.children(parent)
    assert [] = SessionManager.list_background_subagents(ctx.manager, parent)
    refute_received {:child_request, _, _}
  end

  test "new_session rejects a runner that has not yet obtained its starting context, even after id reuse",
       ctx do
    Minga.Events.subscribe(:background_subagent_started)
    parent = start_parent(ctx, nil)

    {old, replacement, next_child} =
      with_suspended(parent, fn ->
        {
          :gen_server.send_request(parent, spawn_request("retired before launch")),
          :gen_server.send_request(parent, :new_session),
          :gen_server.send_request(parent, spawn_request("next child"))
        }
      end)

    assert {:reply, {:ok, [%Record{id: id, run_seq: seq, runner: retired}]}} =
             :gen_server.wait_response(old, wait_timeout())

    assert {:reply, :ok} = :gen_server.wait_response(replacement, wait_timeout())

    assert {:reply, {:ok, [%Record{id: ^id, run_seq: ^seq, runner: current}]}} =
             :gen_server.wait_response(next_child, wait_timeout())

    ref = Process.monitor(retired)
    assert_receive {:DOWN, ^ref, :process, ^retired, _reason}
    assert_current_child_launch(ctx.manager, parent, current)

    refute_received {:minga_event, :background_subagent_started,
                     %Handle{task: "retired before launch"}}
  end

  test "same-ID MCP Clear rejects a provisional child before publication and prompting", ctx do
    Minga.Events.subscribe(:background_subagent_started)
    parent = start_parent(ctx, nil)
    parent_id = Session.session_id(parent)

    {retired, id, seq, clear, next_child, child_pid} =
      try do
        {retired, id, seq, clear, next_child} =
          with_suspended(ctx.manager, fn ->
            assert {:ok, [%Record{id: id, run_seq: seq, runner: retired}]} =
                     GenServer.call(parent, spawn_request("retired provisional child"))

            ReceiveTrace.await_queued(ctx.manager, fn
              {:"$gen_call", {^retired, _}, {:prepare_runner_child, _, _, _, _, _}} -> true
              _other -> false
            end)

            assert :ok = :sys.suspend(parent)
            clear = Session.request_clear_mcp_session(parent, parent_id)
            next_child = :gen_server.send_request(parent, spawn_request("next child"))
            {retired, id, seq, clear, next_child}
          end)

        provisional = await_provisional_child(parent, retired)
        assert [] = SessionManager.list_background_subagents(ctx.manager, parent)
        {retired, id, seq, clear, next_child, provisional.pid}
      after
        :sys.resume(parent)
      end

    retired_processes = Enum.map([retired, child_pid], &Process.monitor/1)
    assert {:reply, :ok} = :gen_server.wait_response(clear, wait_timeout())
    assert Session.session_id(parent) == parent_id

    assert {:reply, {:ok, [%Record{id: ^id, run_seq: ^seq, runner: current}]}} =
             :gen_server.wait_response(next_child, wait_timeout())

    assert_child_stopped(retired_processes)
    assert_current_child_launch(ctx.manager, parent, current)
    refute_received {:minga_event, :background_subagent_started, %Handle{pid: ^child_pid}}
  end

  test "a grant acknowledged after same-ID replacement cannot publish or prompt the old child",
       ctx do
    Minga.Events.subscribe(:background_subagent_started)
    parent = start_parent(ctx, nil)
    parent_id = Session.session_id(parent)
    gate = hold_runner_activation(ctx.manager)

    assert {:ok, [%Record{id: id, run_seq: seq, runner: retired}]} =
             GenServer.call(parent, spawn_request("retired awaiting activation"))

    assert_receive {:activation_held, %Launch{runner: ^retired, child: child}}
    processes = Enum.map([retired, child], &Process.monitor/1)

    current =
      try do
        clear = Session.request_clear_mcp_session(parent, parent_id)
        assert {:reply, :ok} = :gen_server.wait_response(clear, wait_timeout())

        assert {:ok, [%Record{id: ^id, run_seq: ^seq, runner: current}]} =
                 GenServer.call(parent, spawn_request("next child"))

        current
      after
        send(ctx.manager, gate)
      end

    assert_child_stopped(processes)
    assert_current_child_launch(ctx.manager, parent, current)
    assert Session.session_id(parent) == parent_id
    refute_received {:minga_event, :background_subagent_started, %Handle{pid: ^child}}
  end

  test "same-ID Clear waits for finalization without a sibling's notice starting a turn", ctx do
    Minga.Events.subscribe(:background_subagent_started)
    parent = start_parent(ctx, nil)
    parent_id = Session.session_id(parent)
    Session.add_system_message(parent, "old transcript")
    old_messages = Session.messages(parent)

    assert {:ok, [%Record{id: sibling_id, run_seq: sibling_seq}]} =
             GenServer.call(parent, spawn_request("sibling settles during Clear"))

    %{"sibling settles during Clear" => sibling_turn} =
      await_children(["sibling settles during Clear"])

    sibling = await_started_child(parent, sibling_id)
    sibling_session_id = sibling.session_id
    assert {:ok, sibling_pid} = SessionManager.get_session(ctx.manager, sibling_session_id)
    stale_action = {sibling_id, sibling_pid}
    stale_turn = Session.editor_snapshot(sibling_pid).stop_target
    gate = hold_runner_activation(ctx.manager, :finalize_runner_child)

    assert {:ok, [%Record{id: id, runner: retired}]} =
             GenServer.call(parent, spawn_request("publishes in old conversation"))

    assert_receive {:activation_held, %Launch{runner: ^retired, child: child}}
    processes = Enum.map([retired, child], &Process.monitor/1)

    clear =
      try do
        clear = Session.request_clear_mcp_session(parent, parent_id)
        assert Session.messages(parent) == old_messages
        assert {:ok, %Record{runner: ^retired}} = Session.child(parent, id)
        assert :timeout = :gen_server.wait_response(clear, 0)
        assert {:error, :child_not_active} = Session.send_prompt(child, "before host commit")
        refute_received {:minga_event, :background_subagent_started, %Handle{pid: ^child}}
        send(sibling_turn, {:answer, "cleared sibling answer"})

        assert_receive {:agent_event, ^parent,
                        {:child_agent_settled, ^sibling_session_id, :completed,
                         "cleared sibling answer"}}

        assert Session.messages(parent) == old_messages
        refute_received {:parent_request, _notice}
        clear
      after
        send(ctx.manager, gate)
      end

    assert {:reply, :ok} = :gen_server.wait_response(clear, wait_timeout())

    assert_received {:minga_event, :background_subagent_started,
                     %Handle{pid: ^child, parent_session_id: ^parent_id}}

    assert [{:system, "Session cleared" <> _time, :info}] = Session.messages(parent)
    assert_child_stopped(processes)

    assert {:ok, [%Record{id: ^sibling_id, run_seq: ^sibling_seq, runner: current}]} =
             GenServer.call(parent, spawn_request("next child"))

    assert_current_child_launch(ctx.manager, parent, current)
    assert Session.session_id(parent) == parent_id
    assert {:error, :stale_child} = Session.message_child(parent, stale_action, "old draft")
    assert {:error, :stale_child} = Session.stop_child(parent, stale_action, stale_turn)
    assert {:ok, %Record{status: :running}} = Session.child(parent, sibling_id)
    refute_received {:child_request, _, "old draft"}
  end

  test "a timed-out Clear keeps the conversation and wakes a sibling's pending notice", ctx do
    Minga.Events.subscribe(:background_subagent_started)
    parent = start_parent(ctx, nil)
    parent_id = Session.session_id(parent)
    Session.add_system_message(parent, "still this conversation")
    old_messages = Session.messages(parent)

    assert {:ok, [%Record{id: sibling_id}]} =
             GenServer.call(parent, spawn_request("sibling settles on timeout"))

    %{"sibling settles on timeout" => sibling_turn} =
      await_children(["sibling settles on timeout"])

    sibling_session_id = await_started_child(parent, sibling_id).session_id
    gate = hold_runner_activation(ctx.manager, :finalize_runner_child)

    assert {:ok, [%Record{id: id, runner: runner}]} =
             GenServer.call(parent, spawn_request("publication unresolved"))

    assert_receive {:activation_held, %Launch{runner: ^runner, child: child}}

    try do
      clear = Session.request_clear_mcp_session(parent, parent_id)
      assert Session.messages(parent) == old_messages
      send(sibling_turn, {:answer, "retained sibling answer"})

      assert_receive {:agent_event, ^parent,
                      {:child_agent_settled, ^sibling_session_id, :completed,
                       "retained sibling answer"}}

      refute_received {:parent_request, _notice}

      assert {:reply, {:error, :child_replacement_unavailable}} =
               :gen_server.wait_response(clear, wait_timeout())

      assert {:ok, %Record{runner: ^runner}} = Session.child(parent, id)
      assert_receive {:parent_request, messages}
      assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
      assert notice_text(notice) =~ "retained sibling answer"
      await_idle(parent)
    after
      send(ctx.manager, gate)
    end

    assert_receive {:minga_event, :background_subagent_started, %Handle{pid: ^child}}
    clear = Session.request_clear_mcp_session(parent, parent_id)
    assert {:reply, :ok} = :gen_server.wait_response(clear, wait_timeout())
    assert [] = Session.children(parent)
  end

  test "ending a Session still stops its managed children", ctx do
    parent = start_parent(ctx, spawn_call([{"working", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    await_children(["working"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)
    processes = monitor_child(ctx.manager, await_started_child(parent, "agent-1"))

    assert :ok = SessionManager.stop_session_by_pid(ctx.manager, parent)
    assert_child_stopped(processes)
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp spawn_call(tasks) do
    items =
      Enum.map(tasks, fn
        {task, nil} -> %{"task" => task}
        {task, agent} -> %{"task" => task, "agent" => agent}
      end)

    %{"context" => "shared background", "tasks" => items}
  end

  defp start_parent(ctx, args, opts \\ []) do
    owner = self()
    {hold_notices?, opts} = Keyword.pop(opts, :hold_notices?, false)

    # The first prompt spawns the children; every later call is the parent working on or reading a notice.
    parent_client = fn model, messages, opts ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
        hold_notice(hold_notices?, owner, messages)
        parent_turn(owner, model, messages, args)
      end
    end

    defaults = [
      provider: Native,
      model_name: @model,
      persist?: false,
      session_store_dir: ctx.store_dir,
      artifact_runtime: ctx.artifact_runtime,
      options_server: ctx.options,
      hooks_enabled?: false,
      child_runner_supervisor: ctx.runners,
      provider_opts:
        Keyword.merge(ctx.provider_opts, project_root: ctx.root, llm_client: parent_client)
    ]

    assert {:ok, _id, parent} =
             SessionManager.start_session(ctx.manager, Keyword.merge(defaults, opts))

    assert :ok = Session.subscribe(parent)
    assert is_pid(Session.get_provider(parent))
    parent
  end

  defp hold_notice(hold_notices?, owner, messages) do
    if hold_notices? and Enum.any?(messages, &JobNotice.notice?/1) do
      send(owner, {:held_parent_notice, messages})

      receive do
        :release_notice -> :ok
      after
        wait_timeout() -> raise "test did not replace the conversation"
      end
    end
  end

  defp await_waiter(parent) do
    HandledObserver.await(parent, &List.first(&1.children.waiters))
  end

  defp await_started_child(parent, id) do
    HandledObserver.await(parent, fn state ->
      case MingaAgent.Session.Children.fetch(state.children, id) do
        {:ok, %Record{session_id: session_id} = record} when is_binary(session_id) -> record
        _starting -> nil
      end
    end)
  end

  defp monitor_child(manager, %Record{runner: runner, session_id: session_id}) do
    assert {:ok, child} = SessionManager.get_session(manager, session_id)
    Enum.map([runner, child], &Process.monitor/1)
  end

  defp assert_child_stopped(refs) do
    for ref <- refs do
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    end
  end

  defp child_run_key(parent, runner) do
    {_owner, run} = :sys.get_state(parent).children.capabilities[runner]
    run
  end

  defp hold_runner_activation(manager, boundary \\ :ready_runner_child) do
    owner = self()
    gate = make_ref()

    hook = fn
      :armed, {:in, message}, _ when elem(message, 0) == boundary ->
        receipt = elem(message, 1)
        send(owner, {:activation_held, receipt})

        receive do
          ^gate -> :released
        after
          wait_timeout() -> raise "test did not release runner activation"
        end

      state, _event, _name ->
        state
    end

    assert :ok = :sys.install(manager, {gate, hook, :armed})
    gate
  end

  defp hold_child_prompt(parent) do
    owner = self()
    gate = make_ref()

    hook = fn
      :armed, {:in, {:"$gen_call", {runner, _}, {:authorize_child_prompt, _, _, _}}}, _ ->
        send(owner, {:child_prompt_held, runner})

        receive do
          ^gate -> :released
        after
          wait_timeout() -> raise "test did not release child prompt authorization"
        end

      state, _event, _name ->
        state
    end

    assert :ok = :sys.install(parent, {gate, hook, :armed})
    gate
  end

  defp hold_task_tool(registry) do
    owner = self()
    {:ok, spec} = ToolRegistry.lookup(registry, "task")

    build = fn context ->
      execute = spec.build.(context)

      fn args ->
        send(owner, {:task_worker_held, self()})

        receive do
          :launch_child -> execute.(args)
        after
          wait_timeout() -> raise "test did not release task tool"
        end
      end
    end

    assert :ok = ToolRegistry.register(registry, %{spec | build: build})
  end

  defp spawn_request(task),
    do: {:spawn_children, "shared background", [%{agent: :task, task: task}]}

  defp with_suspended(pid, fun) do
    assert :ok = :sys.suspend(pid)

    try do
      fun.()
    after
      :sys.resume(pid)
    end
  end

  defp await_provisional_child(parent, runner) do
    ReceiveTrace.await_queued(parent, &child_start_request?(&1, runner))
    {:messages, messages} = Process.info(parent, :messages)

    {:"$gen_call", _, {:accept_child_start, _, handle, _key}} =
      Enum.find(messages, &child_start_request?(&1, runner))

    handle
  end

  defp child_start_request?({:"$gen_call", {runner, _}, {:accept_child_start, _, _, _}}, runner),
    do: true

  defp child_start_request?(_message, _runner), do: false

  defp assert_current_child_launch(manager, parent, current) do
    assert_receive {:minga_event, :background_subagent_started,
                    %Handle{parent_pid: ^parent, task: "next child"} = handle}

    await_children(["next child"])
    parent_id = Session.session_id(parent)
    assert handle.parent_session_id == parent_id

    assert [%Handle{task: "next child"}] =
             SessionManager.list_background_subagents(manager, parent)

    assert [%Record{runner: ^current, session_id: session_id}] = Session.children(parent)
    assert session_id == handle.session_id
  end

  defp parent_turn(owner, model, messages, args) do
    if is_nil(args) or Enum.any?(messages, &(&1.role == :tool or JobNotice.notice?(&1))) do
      send(owner, {:parent_request, messages})
      stream(model, [StreamChunk.text("parent keeps working")], :stop)
    else
      {tool, arguments} = if is_tuple(args), do: args, else: {"task", args}
      stream(model, [StreamChunk.tool_call(tool, arguments, %{id: "child-tool"})], :tool_use)
    end
  end

  defp child_turn(owner, model, messages) do
    %{content: content} = messages |> Enum.reverse() |> Enum.find(&(&1.role == :user))
    prompt = for %{type: :text, text: text} <- content, into: "", do: text
    send(owner, {:child_request, self(), prompt})

    receive do
      {:answer, answer} ->
        stream(model, [StreamChunk.text(answer)], :stop)

      {:git_tool, name, args} ->
        stream(model, [StreamChunk.tool_call(name, args, %{id: name})], :tool_use)
    after
      wait_timeout() -> raise "test did not release child transport"
    end
  end

  # Collects each child's first request, keyed by the task it was given.
  defp await_children(tasks) do
    Map.new(tasks, fn _ ->
      assert_receive {:child_request, turn, prompt}
      task = Enum.find(tasks, &String.contains?(prompt, "## Task\n\n" <> &1))
      assert task, "unexpected child prompt: #{prompt}"
      assert prompt =~ "## Context\n\nshared background"
      {task, turn}
    end)
  end

  defp await_idle(session) do
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  defp tool_result_text(messages) do
    messages
    |> Enum.filter(&(&1.role == :tool))
    |> Enum.flat_map(& &1.content)
    |> Enum.map_join("\n", &Map.get(&1, :text, ""))
  end

  defp notice_text(%{content: [%{text: text}]}), do: text

  defp stream(model, chunks, finish_reason) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}, finish_reason: :stop} end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: Stream.concat(chunks, [StreamChunk.meta(%{finish_reason: finish_reason})]),
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new()
     }}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
