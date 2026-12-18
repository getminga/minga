defmodule MingaEditor.Shell.Traditional.TasksDrawerOpenTest do
  @moduledoc """
  Where the drawer's ↩ and i take you: the exact conversation comes to the front and the drawer lets go of the keyboard.
  """

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.Protocol.Opcodes
  alias MingaAgent.Event
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.ToolApproval.{Preview, Public, Target}
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Protocol.GUI
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias Minga.Test.ScopedInputHelpers

  defp state_with_task(events) do
    {state, session, _file} = ScopedInputHelpers.activated_agent_state()
    id = Conversations.focused_id(state)
    state = ConversationWorkflow.close_visible(state)

    state =
      Enum.reduce(
        [{:title_changed, "Add tests"} | events],
        TaskWorkflow.follow(state, session, session_id: id),
        &TaskWorkflow.observe(&2, session, &1)
      )

    {TasksDrawerWorkflow.open(state), id}
  end

  defp drawers(state), do: TraditionalState.drawers(state.shell_runtime.state)

  test "output offers the actual task root, exact named source and retained draft, and rejects a replaced offer" do
    root = Minga.Test.TempDir.create!()
    first = Path.join(root, "first.ex")
    second = Path.join(root, "second.ex")
    File.write!(first, "first line\nfirst exact source\n")
    File.write!(second, "second exact source\n")
    result = "first.ex:2 second.ex:1\nfailure bytes: α  β"
    failure = "Task stopped: test failure"

    events = [
      {:status_changed, :tool_executing},
      {:tool_started,
       %ToolStart{tool_call_id: "shell", name: "shell", args: %{"command" => "mix test"}}},
      {:tool_ended,
       %MingaAgent.Event.ToolEnd{
         tool_call_id: "shell",
         name: "shell",
         outcome: :error,
         result: result
       }},
      {:error, failure}
    ]

    {state, id} = state_with_task(events)
    state = Conversations.update(state, id, &Conversation.in_project(&1, root))
    state = TasksDrawerWorkflow.run(state, :tasks_output)
    model = output_model(state)
    assert model.name == "*minga-output*"
    assert model.view_title =~ "Open first.ex:2"
    assert "$ shell: mix test" in model.view_lines
    assert failure in model.view_lines
    assert {"f", "Ask Minga to fix"} in model.hints
    assert {"↩", "Open file:line"} in model.hints

    {:handled, prefix} = MingaEditor.Input.TasksDrawer.handle_key(state, ?], 0)
    {:handled, next} = MingaEditor.Input.TasksDrawer.handle_key(prefix, ?], 0)
    next_model = output_model(next)
    assert next_model.view_title =~ "Open second.ex:1"
    refute next_model.key_offer == model.key_offer
    assert TasksDrawerWorkflow.click(next, "", "↩", {model.key_offer, false}) == next
    assert TasksDrawerWorkflow.run(next, :tasks_open, {model.key_offer, false}) == next
    {:handled, prefix} = MingaEditor.Input.TasksDrawer.handle_key(next, ?[, 0)
    {:handled, previous} = MingaEditor.Input.TasksDrawer.handle_key(prefix, ?[, 0)
    assert output_model(previous).view_title =~ "Open first.ex:2"

    for {key, offer} <- [{?q, model.key_offer}, {27, 0}] do
      {:handled, returned} =
        MingaEditor.Input.TasksDrawer.handle_key(next, key, 0, {offer, false})

      assert output_model(returned).view == :list
      assert TasksDrawerWorkflow.focused?(returned)
      assert drawers(returned).selected == elem(drawers(next).view, 1)

      {:handled, closed} =
        MingaEditor.Input.TasksDrawer.handle_key(returned, ?q, 0, {offer, false})

      refute Drawers.showing?(drawers(closed), :tasks)
      assert closed.workspace.windows.active == state.workspace.windows.active
    end

    unfocused = TasksDrawerWorkflow.release(next)
    pointer_model = output_model(unfocused)
    refute pointer_model.focused?
    assert pointer_model.key_offer == next_model.key_offer
    assert pointer_model.hints == Enum.reject(next_model.hints, &match?({"j/k", _}, &1))
    returned = TasksDrawerWorkflow.click(unfocused, "", "q", {0, false})
    assert output_model(returned).view == :list
    assert TasksDrawerWorkflow.focused?(returned)

    File.write!(first, "first line\nchanged source\n")
    assert output_model(state).key_offer == model.key_offer
    rejected = TasksDrawerWorkflow.click(state, "", "↩", {model.key_offer, false})
    assert NoticeWorkflow.message(rejected) =~ "Location target changed"
    assert drawers(rejected).view == drawers(state).view
    assert rejected.workspace.buffers.active == state.workspace.buffers.active
    File.write!(first, "first line\nfirst exact source\n")

    {:handled, opened} =
      MingaEditor.Input.TasksDrawer.handle_key(state, 13, 0, {model.key_offer, false})

    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == first

    assert Minga.Buffer.content(opened.workspace.buffers.active) ==
             "first line\nfirst exact source\n"

    assert Minga.Buffer.cursor(opened.workspace.buffers.active) == {1, 0}
    refute TasksDrawerWorkflow.focused?(opened)

    opened = TasksDrawerWorkflow.click(unfocused, "", "↩", {pointer_model.key_offer, false})
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == second
    assert Minga.Buffer.content(opened.workspace.buffers.active) == "second exact source\n"
    assert Minga.Buffer.cursor(opened.workspace.buffers.active) == {0, 0}

    {:handled, asked} =
      MingaEditor.Input.TasksDrawer.handle_key(state, ?f, 0, {model.key_offer, false})

    assert Conversations.focused_id(asked) == id
    draft = MingaEditor.Agent.PromptBuffer.prompt_text(asked.workspace.agent_ui)
    assert draft =~ result
    assert draft =~ failure
    assert draft =~ "mix test"
    refute TasksDrawerWorkflow.focused?(asked)

    returned = TasksDrawerWorkflow.run(state, :tasks_back, {model.key_offer, false})
    assert output_model(returned).view == :list
    assert TasksDrawerWorkflow.focused?(returned)
    assert TasksDrawerWorkflow.click(returned, "", "f", {model.key_offer, false}) == returned

    {:ok, %{session: session}} = Conversations.fetch(state, id)
    replaced = TaskWorkflow.observe(state, session, {:error, "Replacement failure"})
    refute output_model(replaced).key_offer == model.key_offer
    assert TasksDrawerWorkflow.click(replaced, "", "f", {model.key_offer, false}) == replaced
    assert TasksDrawerWorkflow.run(replaced, :tasks_retry, {model.key_offer, false}) == replaced
  end

  test "Ask keeps the failed record open with a notice when its conversation cannot be mounted" do
    {state, _id} = state_with_task([{:status_changed, :thinking}, {:error, "Task failed"}])
    list_keys = Minga.Keymap.Scope.Tasks.keymap(:normal, tasks_view: :list)
    assert Minga.Keymap.Bindings.lookup(list_keys, {?f, 0}) == :not_found

    state = TasksDrawerWorkflow.run(state, :tasks_output)
    model = output_model(state)
    assert {"f", "Ask Minga to fix"} in model.hints

    # With no source pane available there is nowhere to mount the conversation.
    workspace = MingaEditor.Session.State.set_windows(state.workspace, %Windows{})
    state = %{state | workspace: workspace}
    next = TasksDrawerWorkflow.click(state, "", "f", {model.key_offer, false})

    assert NoticeWorkflow.message(next) =~ "Cannot open this agent's view to draft a fix"
    assert TasksDrawerWorkflow.focused?(next)
    assert output_model(next).view == :output
    refute Conversations.focused_id(next)
  end

  test "an unavailable local reference and a successful settlement do not advertise inert recovery actions" do
    {state, id} = state_with_task([{:status_changed, :thinking}, {:error, "missing.ex:9999"}])

    state =
      Conversations.update(state, id, &Conversation.in_project(&1, Minga.Test.TempDir.create!()))

    state = TasksDrawerWorkflow.run(state, :tasks_output)
    model = output_model(state)
    assert model.view_title =~ "No valid local file:line"
    refute Enum.any?(model.hints, &(elem(&1, 0) == "↩"))
    assert TasksDrawerWorkflow.run(state, :tasks_open, {model.key_offer, false}) == state

    {state, _id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])
    state = TasksDrawerWorkflow.run(state, :tasks_output)
    model = output_model(state)
    assert model.view_title =~ "Done"
    refute model.view_title =~ "Ask unavailable"
    refute Enum.any?(model.hints, &(elem(&1, 0) in ["r", "f", "↩"]))
  end

  test "Retry on a waiting row with a stale or missing target leaves the newer stopped turn alone" do
    session =
      start_supervised!(
        {Session,
         provider: Minga.Test.SessionContinuationProvider,
         provider_opts: [test_pid: self()],
         persist?: false}
      )

    assert :ok = Session.subscribe(session, self())
    assert :ok = Session.send_prompt(session, "Retry this request")
    assert_receive {:continuation_request, _request}
    assert %{stop_target: {id, _} = old_target} = Session.editor_snapshot(session)

    Minga.Test.SessionCase.send_provider_event(
      session,
      %Event.RetryScheduled{attempt: 1, delay_ms: 40_000, reason: "HTTP 429"}
    )

    assert_receive {:agent_event, ^session, {:retry_scheduled, 40_000, "HTTP 429"} = wait}

    waiting =
      MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
      |> TaskWorkflow.follow(session, session_id: id, title: "Retry this request")
      |> TaskWorkflow.observe(session, {:status_changed, :thinking})
      |> TaskWorkflow.observe(session, {:stop_target_changed, old_target})
      |> TaskWorkflow.observe(session, wait)
      |> TasksDrawerWorkflow.open()

    assert :ok = Session.stop_turn(session, old_target)
    assert :ok = Session.continue_stopped(session, old_target)
    assert_receive {:continuation_request, _request}
    assert %{stop_target: {^id, _} = new_target} = Session.editor_snapshot(session)
    refute new_target == old_target
    assert :ok = Session.stop_turn(session, new_target)

    assert %{state: :waiting, actions: [{"r", "Retry now"}]} =
             waiting |> output_model() |> TasksDrawer.selected()

    rejected = TasksDrawerWorkflow.run(waiting, :tasks_retry)
    assert NoticeWorkflow.message(rejected) =~ "stale turn"

    missing = TaskWorkflow.observe(waiting, session, {:stop_target_changed, nil})
    assert %{state: :waiting, actions: []} = missing |> output_model() |> TasksDrawer.selected()
    assert TasksDrawerWorkflow.run(missing, :tasks_retry) == missing

    assert %{continue_target: ^new_target} = Session.editor_snapshot(session)
    refute_received {:continuation_request, _request}
  end

  defp output_model(state) do
    TasksDrawerBuilder.build_for_editor(state, TasksDrawerWorkflow.focused?(state))
  end

  test "↩ on a working task brings its conversation to the front and closes the drawer" do
    {state, id} = state_with_task([{:status_changed, :thinking}])
    source = Windows.active_struct(state.workspace.windows)
    refute Windows.find_conversation(state.workspace.windows, id)

    state = TasksDrawerWorkflow.run(state, :tasks_open)

    assert Conversations.focused_id(state) == id
    assert {:ok, %{content: content}} = Windows.fetch(state.workspace.windows, source.id)
    assert content == source.content
    refute Drawers.showing?(drawers(state), :tasks)
    refute TasksDrawerWorkflow.focused?(state)
  end

  test "Enter opens the displayed matching task after the selected task finishes" do
    {state, finished_id} = state_with_task([{:status_changed, :thinking}])
    {:ok, %{session: finished_session}} = Conversations.fetch(state, finished_id)
    {:ok, remaining_session} = Minga.Test.StubServer.start_link()
    remaining_id = "remaining-task"

    remaining =
      Conversation.new(remaining_id, UIState.new()) |> Conversation.attach(remaining_session)

    state =
      state
      |> Conversations.open(remaining)
      |> TaskWorkflow.follow(remaining_session, session_id: remaining_id, title: "Remaining task")
      |> TaskWorkflow.observe(remaining_session, {:status_changed, :thinking})

    finished_row = child_row(state, "Add tests")
    remaining_row = child_row(state, "Remaining task")

    state =
      state
      |> TasksDrawerWorkflow.select(finished_row)
      |> TasksDrawerWorkflow.apply_filter("Working")

    model = TasksDrawerBuilder.build(state.agent_connection.tasks, drawers(state), 0, true, nil)

    assert %{"Add tests" => true, "Remaining task" => false} =
             Map.new(model.rows, &{&1.title, &1.selected?})

    state = TaskWorkflow.observe(state, finished_session, {:status_changed, :idle})

    model = TasksDrawerBuilder.build(state.agent_connection.tasks, drawers(state), 0, true, nil)
    assert [%{id: ^remaining_row, selected?: true, title: "Remaining task"}] = model.rows

    assert {:handled, opened} = MingaEditor.Input.TasksDrawer.handle_key(state, 13, 0)
    assert Conversations.focused_id(opened) == remaining_id
    assert Windows.find_conversation(opened.workspace.windows, remaining_id)
    refute TasksDrawerWorkflow.focused?(opened)
  end

  test "the only action for an oversized approval opens its actual conversation" do
    path = String.duplicate("tool argument ", 7_000)

    approval =
      Public.new(
        Target.new("session", "request", "call"),
        "write_file",
        %{"path" => path},
        Preview.new(:target, path, [])
      )

    {state, id} = state_with_task([{:approval_pending, approval}])
    [row] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
    selected = TasksDrawerWorkflow.select(state, row)

    model =
      TasksDrawerBuilder.build(selected.agent_connection.tasks, drawers(selected), 0, true, nil)

    assert [%{id: ^row, actions: [{action, "Open agent"}], approval_offer: 0}] = model.rows

    opened = TasksDrawerWorkflow.click(selected, row, action)

    assert Conversations.focused_id(opened) == id
    assert Windows.find_conversation(opened.workspace.windows, id)
    refute Drawers.showing?(drawers(opened), :tasks)
  end

  test "i inspects a task by opening its conversation" do
    {state, id} = state_with_task([{:status_changed, :thinking}])

    state = TasksDrawerWorkflow.run(state, :tasks_inspect)

    assert Conversations.focused_id(state) == id
    refute Drawers.showing?(drawers(state), :tasks)
  end

  test "Inspect reports a missing parent conversation without leaving the drawer" do
    state = unplaced_child()
    row = child_row(state, "Audit the previous draft")
    next = TasksDrawerWorkflow.click(state, row, "i")

    assert TasksDrawerWorkflow.focused?(next)
    assert next.workspace.windows == state.workspace.windows
    assert NoticeWorkflow.message(next) =~ "parent agent in this window"
  end

  test "an older record's child Inspect names that record, never the new record's child with the same id" do
    state = unplaced_child()
    [old] = child_rows(state)

    state =
      state
      |> connect("new-record")
      |> observe_child("Audit the previous draft")

    [^old, replacement] = child_rows(state)
    state = TasksDrawerWorkflow.select(state, replacement)
    tasks = state.agent_connection.tasks

    %{pid: old_child} = TasksDrawerBuilder.owner_for(tasks, old)
    %{pid: new_child} = TasksDrawerBuilder.owner_for(tasks, replacement)

    assert TasksDrawerBuilder.inspect_target(tasks, old) ==
             {self(), {"old-record", "child-1", old_child}}

    assert TasksDrawerBuilder.inspect_target(tasks, replacement) ==
             {self(), {"new-record", "child-1", new_child}}

    next = TasksDrawerWorkflow.click(state, old, "i")
    assert TasksDrawerWorkflow.focused?(next)
    assert next.workspace.windows == state.workspace.windows
    assert drawers(next).selected == old
  end

  test "the drawer and click wire name the exact child of a long brief" do
    state = unplaced_child(String.duplicate("x", 512))

    model =
      TasksDrawerBuilder.build(
        state.agent_connection.tasks,
        drawers(state),
        System.os_time(:millisecond),
        true,
        TraditionalState.tasks_cover_title(state.shell_runtime.state)
      )

    [%{depth: 0}, %{depth: 1, id: row, actions: [{"i", "Inspect"}, {"↩", "Open agent"}]}] =
      model.rows

    size = byte_size(row)
    assert size <= 255

    assert :binary.match(TasksDrawerEncoder.encode_command(model), <<size, row::binary>>) !=
             :nomatch

    assert {:ok, {:tasks_drawer_action, {:click, ^row, "i"}, {0, false}}} =
             GUI.decode_gui_action(
               Opcodes.gui_action_tasks_drawer_action(),
               <<0, 0::64, size, row::binary, 1, "i">>
             )

    tasks = state.agent_connection.tasks
    %{pid: child} = TasksDrawerBuilder.owner_for(tasks, row)

    assert TasksDrawerBuilder.inspect_target(tasks, row) ==
             {self(), {"old-record", "child-1", child}}
  end

  test "↩ on a finished child opens its own conversation, not a review" do
    state = unplaced_child()
    [row] = child_rows(state)
    %{pid: child} = TasksDrawerBuilder.owner_for(state.agent_connection.tasks, row)

    state =
      [{:status_changed, :thinking}, {:status_changed, :idle}]
      |> Enum.reduce(state, &TaskWorkflow.observe(&2, child, &1))
      |> TasksDrawerWorkflow.select(row)

    assert %{state: :done} =
             TasksDrawer.selected(
               TasksDrawerBuilder.build(
                 state.agent_connection.tasks,
                 drawers(state),
                 0,
                 true,
                 nil
               )
             )

    opened = TasksDrawerWorkflow.run(state, :tasks_open)

    refute NoticeWorkflow.message(opened) == "That agent has no review in this window"
    refute Drawers.showing?(drawers(opened), :tasks)
  end

  defp unplaced_child(call \\ "Audit the previous draft") do
    ScopedInputHelpers.base_state(keymap_scope: :editor, agentic_active: false)
    |> TaskWorkflow.follow(self(), title: "Review the draft")
    |> connect("old-record")
    |> observe_child(call)
    |> TasksDrawerWorkflow.open()
  end

  defp connect(state, record, session \\ self()) do
    facts = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, record, nil, make_ref()),
      credential_readiness: :configured,
      provider_phase: :running,
      model_selection: nil,
      operation: :idle,
      problem: nil
    }

    TaskWorkflow.observe(state, session, {:connection_changed, facts})
  end

  # Follows a child the way a `task` call's child is announced; each record's ledger starts at "child-1".
  defp observe_child(state, title) do
    call = {"request", "checkpoint", "task"}

    event = %ToolStart{
      name: "task",
      tool_call_id: "task",
      invocation_key: call,
      entry_id: 1,
      args: %{}
    }

    child = spawn_link(fn -> receive do: (:stop -> :ok) end)

    handle =
      Handle.new(
        session_id: "session-" <> Integer.to_string(System.unique_integer([:positive])),
        pid: child,
        parent_pid: self(),
        task: title,
        call: call,
        child_id: "child-1"
      )

    state
    |> TaskWorkflow.observe(self(), {:tool_started, event})
    |> TaskWorkflow.follow_subagent(handle)
  end

  defp child_rows(state) do
    model =
      TasksDrawerBuilder.build(
        state.agent_connection.tasks,
        drawers(state),
        System.os_time(:millisecond),
        false,
        TraditionalState.tasks_cover_title(state.shell_runtime.state)
      )

    for %{depth: 1, id: id} <- model.rows, do: id
  end

  defp child_row(state, title) do
    model =
      TasksDrawerBuilder.build(
        state.agent_connection.tasks,
        drawers(state),
        System.os_time(:millisecond),
        false,
        TraditionalState.tasks_cover_title(state.shell_runtime.state)
      )

    Enum.find(model.rows, &(&1.title == title)).id
  end

  test "↩ on a done task with no live connection does not review another task" do
    {state, id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])

    state = TasksDrawerWorkflow.run(state, :tasks_open)

    assert Conversations.focused_id(state) == id

    assert NoticeWorkflow.message(state) == "That agent's review is not connected"
  end

  for query <- ["", "Done"] do
    test "stale Review activation leaves the drawer open after its session loads another conversation (filter #{inspect(query)})" do
      {state, old_id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])
      [displayed] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
      %{pid: session} = TasksDrawerBuilder.entry_for(state.agent_connection.tasks, displayed)
      new_id = "second-record"
      replacement = Conversation.new(new_id, UIState.new()) |> Conversation.attach(session)

      state =
        state
        |> TasksDrawerWorkflow.select(displayed)
        |> TasksDrawerWorkflow.apply_filter(unquote(query))

      before =
        TasksDrawerBuilder.build(state.agent_connection.tasks, drawers(state), 0, true, nil)

      assert [%{id: ^displayed, selected?: true}] = before.rows

      after_rebind =
        state
        |> Conversations.close(old_id)
        |> Conversations.open(replacement)
        |> connect(new_id, session)

      [current] = TasksDrawerBuilder.row_ids(after_rebind.agent_connection.tasks)
      refute current == displayed

      model =
        TasksDrawerBuilder.build(
          after_rebind.agent_connection.tasks,
          drawers(after_rebind),
          0,
          true,
          nil
        )

      assert [%{id: ^current, selected?: true}] = model.rows

      assert {:handled, keyboard} = MingaEditor.Input.TasksDrawer.handle_key(after_rebind, 13, 0)

      for ignored <- [
            TasksDrawerWorkflow.click(after_rebind, displayed, "↩"),
            TasksDrawerWorkflow.run(after_rebind, :tasks_open),
            keyboard
          ] do
        assert TasksDrawerWorkflow.focused?(ignored)
        assert ignored.workspace.windows.active == state.workspace.windows.active
        refute Windows.find_conversation(ignored.workspace.windows, new_id)
      end

      opened =
        after_rebind
        |> TasksDrawerWorkflow.select(current)
        |> TasksDrawerWorkflow.run(:tasks_open)

      assert Conversations.focused_id(opened) == new_id
      refute TasksDrawerWorkflow.focused?(opened)
    end
  end

  test "the Agents drawer Act menu uses This agent and Open agent" do
    {state, _id} = state_with_task([{:status_changed, :thinking}, {:status_changed, :idle}])
    [row] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)

    opened =
      state
      |> TasksDrawerWorkflow.select(row)
      |> TasksDrawerWorkflow.open_act_menu(row, 0)

    menu = MingaEditor.Shell.Traditional.ActMenuWorkflow.current(opened)
    model = MingaEditor.Shell.Traditional.ActMenu.model(menu)

    assert [%{label: "Open agent", section: "This agent"}] = model.lead
    assert Enum.all?(model.rows, &(&1.section == "This agent"))
  end

  test "opening the Tasks drawer retires active CUA completion and pending LSP requests" do
    alias Minga.Editing.Completion
    alias MingaEditor.Shell.Traditional.ModalWorkflow
    alias MingaEditor.State.LSP, as: LSPState

    {state, _id} = state_with_task([{:status_changed, :thinking}])

    closed = %{state | interaction: %{state.interaction | editing_model: :cua}}
    req_ref = make_ref()
    completion = Completion.new([%{label: "cua_task", insert_text: "cua_task"}], {0, 0})
    payload = ModalWorkflow.new_completion_payload(nil, completion: completion)

    completing =
      %{
        closed
        | lsp:
            LSPState.track_completion_result_request(
              closed.lsp,
              {req_ref, :primary, :pending, self(), closed.workspace.buffers.active, {nil, 0, 0},
               make_ref(), 1, {0, 0}}
            )
      }
      |> ModalWorkflow.open({:completion, payload})

    assert ModalWorkflow.completion(completing) == completion

    opened = TasksDrawerWorkflow.open(completing)
    assert opened.shell_runtime.state.modal == :none
    assert LSPState.fetch_pending_request(opened.lsp, req_ref) == :error
    assert opened.interaction.editing_model == :cua
  end
end
