defmodule MingaEditor.Shell.Traditional.TasksDrawerOpenTest do
  @moduledoc """
  Where the drawer's ↩ and i take you: the exact conversation comes to the front and the drawer lets go of the keyboard.
  """

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.Protocol.Opcodes
  alias MingaAgent.Event.ToolStart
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

    assert [%{id: ^row, actions: [{action, "Open conversation"}], approval_offer: 0}] = model.rows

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
    assert NoticeWorkflow.message(next) =~ "parent conversation in this window"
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

    assert TasksDrawerBuilder.inspect_target(tasks, old) == {self(), {"old-record", "child-1"}}

    assert TasksDrawerBuilder.inspect_target(tasks, replacement) ==
             {self(), {"new-record", "child-1"}}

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

    [%{depth: 0}, %{depth: 1, id: row, actions: [{"i", "Inspect"}, {"↩", "Open conversation"}]}] =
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

    assert TasksDrawerBuilder.inspect_target(state.agent_connection.tasks, row) ==
             {self(), {"old-record", "child-1"}}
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

    refute NoticeWorkflow.message(opened) == "That task has no review in this window"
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

    assert NoticeWorkflow.message(state) == "That task's review is not connected"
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
end
