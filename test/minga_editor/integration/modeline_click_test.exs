defmodule MingaEditor.Integration.ModelineClickTest do
  @moduledoc """
  A modeline segment's click does what its key does: the frontend sends the segment's target as a GUI `execute_command`, and the running editor handles it as the key would.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.HoverPopup
  alias MingaEditor.HoverPopup.Presenter

  test "the keyboard and More inspect the same rich facts without losing a visual selection" do
    session =
      Registry.drive("edit.modeline.essential", rendering: :enabled, width: 80, height: 24)

    try do
      visual = Session.press(session, "v l")
      before = Session.model(visual)
      assert before.mode == :visual

      keyboard = Session.press(visual, "SPC h m")
      assert %{focused?: true} = Session.model(keyboard).ui.hover_popup
      keyboard_text = HoverPopup.copy_text(inspection(keyboard))

      for fact <- Model.modeline_segments(before) do
        if fact.drop == 0 or fact.id == :minga do
          assert keyboard_text =~ fact.label
          assert keyboard_text =~ fact.key
        end
      end

      closed = Session.press(keyboard, "q")
      refute Model.open?(Session.model(closed), :hover_popup)

      pointer = Session.click(closed, {:gui_action, {:execute_command, "inspect_modeline"}})
      assert HoverPopup.copy_text(inspection(pointer)) == keyboard_text
      restored = Session.model(Session.press(pointer, "esc"))
      assert restored.mode == :visual
      assert restored.focus == before.focus
      assert restored.window.cursor == before.window.cursor
      assert restored.ui.status_bar.data.selection == before.ui.status_bar.data.selection
    after
      Session.stop(session)
    end
  end

  test "tiny inspection traverses every wrapped row of a long file qualifier and pending keys" do
    qualifier = "distinct_directory_with_a_very_long_identity"
    filename = "project_search_retry_timeout_policy.ex"

    session =
      Registry.drive("edit.modeline.inspect", rendering: :enabled, width: 80, height: 24)

    try do
      session = session |> Session.press("q") |> Session.resize(20, 4)

      pending = String.duplicate("9", 40)
      session = Session.press(session, Enum.join(String.graphemes(pending), " "))
      before = Session.model(session)
      assert before.ui.status_bar.data.pending_keys == pending

      session = Session.click(session, {:gui_action, {:execute_command, "inspect_modeline"}})
      popup = inspection(session)
      assert popup.focused
      complete = HoverPopup.copy_text(popup)
      assert complete =~ "#{filename}  #{qualifier}"
      assert complete =~ "SPC ,"
      assert complete =~ "Pending keys: #{pending}"

      for fact <- Model.modeline_segments(before) do
        if fact.drop == 0 or fact.id == :minga do
          assert complete =~ fact.label
          assert complete =~ fact.key
        end
      end

      assert {_row, _col, width, height} = Presenter.terminal_box(popup, {4, 20})
      assert width <= 20 and height <= 3

      {session, pages} = inspect_rows(session, [], 120)
      assert Enum.join(pages) == String.replace(complete, "\n", "")
      assert length(pages) > 10

      previous = inspection(session)
      session = Session.press(session, "k")

      assert inspection(session).terminal_scroll_byte != previous.terminal_scroll_byte or
               inspection(session).scroll_offset != previous.scroll_offset

      refute Model.open?(Session.model(Session.press(session, "q")), :hover_popup)
    after
      Session.stop(session)
    end
  end

  defp inspection(session),
    do: EditorCase.editor_state(session.ctx).shell_runtime.state.hover_popup

  defp inspect_rows(_session, _rows, 0), do: flunk("inspection never reached its last page")

  defp inspect_rows(session, rows, limit) do
    before = inspection(session)
    assert %{focused?: true, content_lines: [line]} = Session.model(session).ui.hover_popup
    row = Enum.map_join(line.segments, & &1.text)
    next = Session.press(session, "j")
    after_scroll = inspection(next)
    rows = [row | rows]

    if {before.scroll_offset, before.terminal_scroll_byte} ==
         {after_scroll.scroll_offset, after_scroll.terminal_scroll_byte} do
      {next, Enum.reverse(rows)}
    else
      inspect_rows(next, rows, limit - 1)
    end
  end

  test "clicking the file segment opens the switcher, as SPC , does" do
    session = Session.start() |> Session.open_file()

    file =
      session |> Session.model() |> Model.modeline_segments() |> Enum.find(&(&1.id == :filename))

    assert %{target: :buffer_list, key: "SPC ,"} = file
    refute session |> Session.model() |> Model.open?(:picker)

    clicked =
      session
      |> Session.click({:gui_action, {:execute_command, Atom.to_string(file.target)}})
      |> Session.model()

    pressed = Session.start() |> Session.open_file() |> Session.press("SPC ,") |> Session.model()

    assert Model.open?(clicked, :picker)
    assert clicked.picker_title == pressed.picker_title
  end

  test "essential modeline facts keep their targets, selection and focus across compact resize" do
    session =
      Registry.drive("edit.modeline.essential", rendering: :enabled, width: 150, height: 38)

    try do
      visual = Session.press(session, "v")
      before = Session.model(visual)
      assert before.mode == :visual
      assert before.focus.surface == :editor

      compact = Session.resize(visual, 80, 24)
      send(session.ctx.editor, {:minga_input, {:frontend_foreground, :background}})
      _ = EditorCase.editor_state(session.ctx)
      send(session.ctx.editor, {:minga_input, {:frontend_foreground, :foreground}})
      _ = EditorCase.editor_state(session.ctx)
      after_resize = Session.model(compact)

      assert after_resize.mode == :visual
      assert after_resize.focus == before.focus
      assert after_resize.window.cursor == before.window.cursor
      assert after_resize.ui.status_bar.data.selection == before.ui.status_bar.data.selection

      for id <- [:needs_you, :filename, :change, :minga, :errors, :problem] do
        fact = Enum.find(Model.modeline_segments(before), &(&1.id == id))
        assert fact == Enum.find(Model.modeline_segments(after_resize), &(&1.id == id))
      end

      normal = Session.press(compact, "esc")
      file = Enum.find(Model.modeline_segments(Session.model(normal)), &(&1.id == :filename))

      assert Model.open?(
               Session.model(
                 Session.click(
                   normal,
                   {:gui_action, {:execute_command, Atom.to_string(file.target)}}
                 )
               ),
               :picker
             )
    after
      Session.stop(session)
    end
  end

  test "the change segment jumps to the next review head and never retargets a stale click" do
    session =
      Session.start(
        content: "abc\nseparator\ndef",
        review_edits: [
          {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
          {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
        ]
      )
      |> Session.press("gg")

    buffer = EditorCase.active_window_buffer(session.ctx)

    assert %{text: "change 1/2", key: "]h"} = change_segment(session)
    target = encoded_review_target(session)
    click = {:gui_action, {:execute_command, target}}

    session = Session.click(session, click)
    assert Buffer.cursor(buffer) == {2, 0}
    assert %{text: "change 2/2"} = change_segment(session)

    keep_and_wait(session, buffer, "gg:Minga keep<CR>")
    refute change_segment(session)
    Session.click(session, click)
    assert Buffer.cursor(buffer) == {0, 0}
  end

  test "editing between pending regions leaves the modeline inactive until reaching a region" do
    session =
      Session.start(
        content: "abc\nseparator\ndef",
        review_edits: [
          {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
          {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
        ]
      )
      |> Session.press("gg")

    assert %{text: "change 1/2"} = change_segment(session)
    EditorCase.send_keys_sync(session.ctx, "j0i!<Esc>")
    buffer = EditorCase.active_window_buffer(session.ctx)
    assert Buffer.content(buffer) == "ABC\n!separator\nDEF"
    refute change_segment(session)
    session = Session.press(session, "G0")
    assert Buffer.cursor(buffer) == {2, 0}
    assert %{text: "change 2/2"} = change_segment(session)
  end

  test "a human insertion inside the ribbon does not add a head or become a review target" do
    session =
      Session.start(
        content: "abc\nseparator\ndef",
        review_edits: [
          {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
          {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
        ]
      )
      |> Session.press("gg")

    assert %{text: "change 1/2"} = change_segment(session)
    EditorCase.send_keys_sync(session.ctx, "li!<Esc>0")
    assert %{text: "change 1/2"} = change_segment(session)

    session = Session.press(session, "l")
    refute change_segment(session)
    session = Session.press(session, "l")
    assert %{text: "change 1/2"} = change_segment(session)

    buffer = EditorCase.active_window_buffer(session.ctx)
    keep_and_wait(session, buffer, ":Minga keep<CR>G0")
    assert %{text: "change 1/1"} = change_segment(session)
  end

  defp keep_and_wait(session, buffer, keys) do
    Minga.Events.subscribe(:buffer_review_changed, registry: session.ctx.events_registry)
    EditorCase.send_keys_sync(session.ctx, keys)

    assert_receive {:minga_event, :buffer_review_changed,
                    %Minga.Events.BufferEvent{buffer: ^buffer}}
  end

  defp change_segment(session) do
    session |> Session.model() |> Model.modeline_segments() |> Enum.find(&(&1.id == :change))
  end

  defp encoded_review_target(session) do
    model = Session.model(session)
    packet = StatusBarEncoder.encode_command(model.ui.status_bar)
    [target] = Regex.run(~r/next_minga_change_at:\d+:<\d+\.\d+\.\d+>:\d+:\d+:\d+/, packet)
    target
  end
end
