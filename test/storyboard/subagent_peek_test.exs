defmodule Minga.Storyboard.SubagentPeekTest do
  use ExUnit.Case, async: true

  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias Minga.Test.Storyboard.SubagentPeekProvider

  @tag :storyboard
  test "a scout and batch each open their own child beside the parent" do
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

    assert %{assignment: "Editorial and Jargon Roaster", brief_blocks: blocks} =
             model.ui.subagent_peek.details

    assert Enum.any?(blocks, &(&1.kind == :table))
    assert Enum.any?(blocks, &(&1.kind == :heading))
    assert Enum.any?(blocks, &(&1.kind == :code_block))

    Session.stop(keyboard)

    pointer = Session.start(entry.start)
    parent = Session.window_id(pointer)
    assert Registry.classify(Session.model(pointer)) == "minga.conversation"

    scout =
      Session.click(
        pointer,
        {:subagent_started, "Review the remote-host indicator at a narrow chat width."}
      )

    assert %{
             title: "Review the remote-host indicator at a narrow chat width.",
             state: :working,
             siblings: [_]
           } =
             Session.model(scout).ui.subagent_peek.pane

    pointer = Session.press(scout, "q")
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

    session = Session.click(session, {:subagent_started, "4 subagents"})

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
  test "Sessions sidebar opens via SPC a l and exposes the parent conversation" do
    entry = Registry.fetch!("minga.sessions_sidebar")
    keyboard = Registry.drive(entry)
    model = Session.model(keyboard)
    assert Registry.classify(model) == entry.id
    Enum.each(entry.checks, fn check -> assert Check.run(check, model) == :ok end)
    Session.stop(keyboard)
  end
end
