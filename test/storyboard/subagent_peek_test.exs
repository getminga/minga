defmodule Minga.Storyboard.SubagentPeekTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias Minga.Test.Storyboard.SubagentPeekProvider

  @tag :storyboard
  test "the displayed Started row opens the same child as stepping through its batch" do
    entry = Registry.fetch!("minga.subagent.peek")
    keyboard = Registry.drive(entry)
    model = Session.model(keyboard)
    Enum.each(entry.checks, fn check -> assert Check.run(check, model) == :ok end)
    assert Registry.classify(model) == entry.id
    assert model.ui.subagent_peek.pane.elapsed == "0s"
    state = EditorCase.editor_state(keyboard.ctx)
    assert MingaEditor.Title.format_gui(state) == "Minga"

    assert state
           |> MingaEditor.RenderPipeline.Input.from_editor_state()
           |> MingaEditor.Title.format_gui() ==
             "Minga"

    assert model.ui.status_bar.content_kind == :agent
    assert %{icon: nil} = Enum.find(Model.modeline_segments(model), &(&1.id == :filename))
    assert %{text: "1 working"} = Enum.find(Model.modeline_segments(model), &(&1.id == :minga))
    assert model.ui.subagent_peek.pane.title == "Editorial and Jargon Roaster"

    Session.stop(keyboard)

    pointer = Session.start(entry.start)
    parent = Session.window_id(pointer)
    assert Registry.classify(Session.model(pointer)) == "minga.conversation"
    pointer = Enum.reduce(entry.click_reach, pointer, &Session.click(&2, &1))
    peek = Session.model(pointer).ui.subagent_peek.pane
    assert peek.title == "Editorial and Jargon Roaster"
    assert peek.window_id != parent

    pointer = Session.press(pointer, "za")
    assert Session.model(pointer).ui.subagent_peek.pane.brief_open?
    pointer = Session.press(pointer, "]]")
    assert %{index: 2, window_id: same_peek} = Session.model(pointer).ui.subagent_peek.pane
    assert same_peek == peek.window_id
    pointer = Session.press(pointer, "[[ q")
    assert Session.window_id(pointer) == parent
    assert Registry.classify(Session.model(pointer)) == "minga.conversation"
    Session.stop(pointer)
  end

  @tag :storyboard
  test "child messages and unsent drafts stay with their exact sibling and close preserves source and parent" do
    entry = Registry.fetch!("minga.subagent.peek")
    start = Keyword.update!(entry.start, :conversation, &Keyword.put(&1, :draft, "parent draft"))
    session = Session.start(start)
    parent = Session.window_id(session)

    source =
      session.ctx
      |> EditorCase.editor_state()
      |> then(
        &Enum.find(&1.workspace.buffers.list, fn pid ->
          Minga.Buffer.file_path(pid) == session.file
        end)
      )

    assert is_pid(source)
    source_cursor = Minga.Buffer.cursor(source)
    assert Session.model(session).ui.agent_chat.prompt == "parent draft"
    session = Session.press(session, "esc")

    session = Session.click(session, {:subagent_started, "Started 4 subagents"})

    %{window_id: window, token: first, siblings: [_, {second, _, _} | _]} =
      Session.model(session).ui.subagent_peek.pane

    session =
      session
      |> Session.press("i")
      |> Session.paste("exact child follow-up")
      |> Session.press("esc")

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :sibling, window, first, second, {0, 0}}}
      )

    assert %{token: ^second, prompt: "", window_id: ^window} =
             Session.model(session).ui.subagent_peek.pane

    session =
      session |> Session.press("i") |> Session.paste("second draft") |> Session.press("esc")

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :submit, window, first, "", {0, 0}}}
      )

    assert %{token: ^second, prompt: "second draft"} =
             Session.model(session).ui.subagent_peek.pane

    session = Session.press(session, "[[")

    assert %{token: ^first, prompt: "exact child follow-up", cursor: cursor} =
             Session.model(session).ui.subagent_peek.pane

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :compose, window, first, "", cursor}}
      )

    assert Session.model(session).ui.subagent_peek.pane.editing?

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :submit, window, first, "", {0, 0}}}
      )

    EditorCase.wait_until(
      session.ctx,
      fn _ ->
        peek = Session.model(session).ui.subagent_peek

        with %{token: ^first, prompt: "", sending?: false} <- peek.pane,
             {_, messages, _} <- peek.transcript do
          # A transcript row is `{id, body}` or, for a turn row, `{id, body, presentation}`.
          Enum.any?(messages, &match?({:user, "exact child follow-up"}, elem(&1, 1)))
        else
          _ -> false
        end
      end,
      message: "expected the exact child to receive its follow-up"
    )

    session = session |> Session.press("esc") |> Session.press("]]")

    assert %{token: ^second, prompt: "second draft"} =
             Session.model(session).ui.subagent_peek.pane

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :brief, window, second, "", {0, 0}}}
      )

    assert Session.model(session).ui.subagent_peek.pane.brief_open?

    session =
      Session.click(
        session,
        {:gui_action, {:subagent_peek_action, :close, window, second, "", {0, 0}}}
      )

    assert Session.window_id(session) == parent
    assert Session.model(session).ui.agent_chat.prompt == "parent draft"
    assert Minga.Buffer.cursor(source) == source_cursor
    Session.stop(session)
  end

  @tag :storyboard
  test "a real child report uses sampled elapsed time, not the runner's clock" do
    for {started_at, elapsed_ms, label} <- [
          {750, 400, "0s"},
          {1_150, 400, "0s"},
          {750, 1_400, "1s"}
        ] do
      clock = SubagentPeekProvider.task_clock(started_at, elapsed_ms)
      session = Registry.drive("minga.subagent.peek", agent_task_clock: clock)

      assert %{state: :done, elapsed: ^label, brief_open?: false, result: result} =
               Session.model(session).ui.subagent_peek.pane

      assert result =~ "unsupported comparisons"
      Session.stop(session)
    end
  end

  @tag :storyboard
  test "Tasks Inspect opens the selected second child and q restores the parent" do
    entry = Registry.fetch!("minga.tasks.child_selected")
    keyboard = Registry.drive(entry, agent_task_clock: SubagentPeekProvider.task_clock(750))
    model = Session.model(keyboard)
    assert Registry.classify(model) == entry.id
    Enum.each(entry.checks, fn check -> assert Check.run(check, model) == :ok end)

    assert %{title: "Fact-Check Auditor", age: "now"} =
             TasksDrawer.selected(model.ui.tasks_drawer)

    keyboard |> Session.press("i") |> assert_second_child()
    Session.stop(keyboard)

    # Click a different row from the displayed selection, while the exact parent is in another tab.
    conversation = Keyword.put(entry.start[:conversation], :open?, false)
    pointer = Session.start(conversation: conversation)
    refute Model.open?(Session.model(pointer), :agent_chat)

    pointer
    |> Session.press("SPC a l")
    |> Session.click({:tasks_row, "Editorial and Jargon Roaster", "select"})
    |> Session.click({:tasks_row, "Fact-Check Auditor", "i"})
    |> assert_second_child()

    Session.stop(pointer)
  end

  defp assert_second_child(session) do
    EditorCase.wait_until(
      session.ctx,
      fn _state ->
        match?(%{pane: %{focused?: true}}, Session.model(session).ui.subagent_peek)
      end,
      message: "expected drawer Inspect to focus a child beside its parent"
    )

    model = Session.model(session)
    assert Registry.classify(model) == "minga.subagent.peek"
    refute model.ui.tasks_drawer.visible?
    assert %{title: "Fact-Check Auditor", index: 2} = model.ui.subagent_peek.pane
    parent = model.ui.subagent_peek.parent_window_id

    closed = Session.press(session, "q")
    assert Session.window_id(closed) == parent
    assert Registry.classify(Session.model(closed)) == "minga.conversation"
  end
end
