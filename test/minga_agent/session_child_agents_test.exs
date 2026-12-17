defmodule MingaAgent.SessionChildAgentsTest do
  # Child agents are real managed Sessions started through a SessionManager, so the test owns named processes.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.HandledObserver
  alias MingaAgent.ArtifactSupervisor
  alias MingaAgent.Credentials
  alias MingaAgent.OAuth
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Session.JobNotice
  alias MingaAgent.SessionManager
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tools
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
        spec.name in ~w(task task_wait task_inspect task_message task_stop read_file) do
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
         background_provider_opts:
           Keyword.merge(provider_opts, llm_client: child_client, project_root: root)}
      )

    %{
      root: root,
      options: options,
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

    assert :ok = Session.stop_child(parent, "agent-1")
    assert_receive {:parent_request, messages}
    assert [notice] = Enum.filter(messages, &JobNotice.notice?/1)
    assert notice_text(notice) =~ "Agent agent-1 (task: slow work) was stopped."
    assert {:ok, %Record{status: {:ended, :cancelled}}} = Session.child(parent, "agent-1")
    await_idle(parent)

    assert :ok = Session.message_child(parent, "agent-1", "please finish now")
    assert_receive {:child_request, turn, "please finish now"}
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

    assert :ok = Session.message_child(parent, "agent-1", "second pass")
    assert_receive {:child_request, turn2, "second pass"}
    {:ok, %Record{runner: runner, run_seq: run2_seq}} = Session.child(parent, "agent-1")
    assert run2_seq > 1

    # Deliver a stale settled event carrying run 1's sequence while run 2 is active.
    send(parent, {:child_agent_event, "agent-1", runner, {:settled, :completed, "stale", 1}})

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

  test "a new conversation does not inherit the replaced conversation's children", ctx do
    parent = start_parent(ctx, spawn_call([{"old work", nil}]))
    assert :ok = Session.send_prompt(parent, "delegate")
    %{"old work" => turn} = await_children(["old work"])
    assert_receive {:parent_request, _after_spawn}
    await_idle(parent)

    assert :ok = Session.new_session(parent)

    # The child of the replaced conversation finishes after the replace.
    send(turn, {:answer, "result for the old conversation"})

    # Absence is the assertion, so this wait is bounded.
    receive do
      {:parent_request, messages} ->
        notices = for message <- messages, JobNotice.notice?(message), do: notice_text(message)
        flunk("the new conversation started a turn carrying #{inspect(notices)}")
    after
      2_000 -> :ok
    end

    assert Session.children(parent) == []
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

  defp start_parent(ctx, args) do
    owner = self()

    # The first prompt spawns the children; every later call is the parent working on or reading a notice.
    parent_client = fn model, messages, opts ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts),
           do: parent_turn(owner, model, messages, args)
    end

    assert {:ok, _id, parent} =
             SessionManager.start_session(ctx.manager,
               provider: Native,
               model_name: @model,
               persist?: false,
               artifact_runtime: ctx.artifact_runtime,
               options_server: ctx.options,
               hooks_enabled?: false,
               child_runner_supervisor: ctx.runners,
               provider_opts:
                 Keyword.merge(ctx.provider_opts,
                   project_root: ctx.root,
                   llm_client: parent_client
                 )
             )

    assert :ok = Session.subscribe(parent)
    assert is_pid(Session.get_provider(parent))
    parent
  end

  defp await_waiter(parent) do
    HandledObserver.await(parent, &(&1.children.waiters != []))
  end

  defp parent_turn(owner, model, messages, args) do
    if Enum.any?(messages, &(&1.role == :tool or JobNotice.notice?(&1))) do
      send(owner, {:parent_request, messages})
      stream(model, [StreamChunk.text("parent keeps working")], :stop)
    else
      stream(model, [StreamChunk.tool_call("task", args, %{id: "spawn"})], :tool_use)
    end
  end

  defp child_turn(owner, model, messages) do
    %{content: content} = messages |> Enum.reverse() |> Enum.find(&(&1.role == :user))
    prompt = for %{type: :text, text: text} <- content, into: "", do: text
    send(owner, {:child_request, self(), prompt})

    receive do
      {:answer, answer} -> stream(model, [StreamChunk.text(answer)], :stop)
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
