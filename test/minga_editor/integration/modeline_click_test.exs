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
      assert Enum.count_until(pages, 11) == 11

      previous = inspection(session)
      session = Session.press(session, "k")

      assert inspection(session).terminal_scroll_byte != previous.terminal_scroll_byte or
               inspection(session).scroll_offset != previous.scroll_offset

      refute Model.open?(Session.model(Session.press(session, "q")), :hover_popup)
    after
      Session.stop(session)
    end
  end

  test "keyless CUA facts are inline actions at the tiny size and stale parser failure is rejected" do
    session =
      Session.start(
        initial_file: true,
        content: "one\ntwo\n",
        rendering: :enabled,
        width: 20,
        height: 4,
        editing_model: :cua,
        recovery_problem: :config,
        options: [space_leader: :off]
      )

    try do
      send(session.ctx.editor, {:minga_highlight, {:parser_unavailable, 0}})
      _ = EditorCase.editor_state(session.ctx)
      before = Session.model(session)

      assert %{target: :parser_restart, key: ""} =
               Enum.find(Model.modeline_segments(before), &(&1.text == "Parser failed"))

      assert before.ui.status_bar.data.modeline_segments.inspection_key == ""

      session = open_inspection(session)
      offer = inspection(session)
      parser_id = link_id(offer, :parser_restart)
      assert is_integer(parser_id)
      assert is_integer(link_id(offer, :open_config))
      refute link_id(offer, :open_config) == parser_id
      session = select_target(session, :parser_restart)
      assert selected_visible?(session, parser_id)

      send(session.ctx.editor, {:minga_highlight, {:parser_restarted, 0, []}})
      _ = EditorCase.editor_state(session.ctx)

      refute Enum.any?(
               Model.modeline_segments(Session.model(session)),
               &(&1.text == "Parser failed")
             )

      assert inspection(session).offer_id == offer.offer_id
      session = activate_link(session, offer, parser_id)
      assert inspection(session).offer_id == offer.offer_id

      refute Enum.any?(
               Model.modeline_segments(Session.model(session)),
               &(&1.text == "Parser failed")
             )

      session = Session.press(session, "q")
      assert Session.model(session).window.cursor == before.window.cursor

      session = open_inspection(session)
      newer = inspection(session)
      session = activate_link(session, offer, parser_id)
      assert inspection(session).offer_id == newer.offer_id
      session = select_target(session, :buffer_list)
      assert selected_visible?(session, link_id(newer, :buffer_list))
      session = Session.press(session, "↩")
      assert Model.open?(Session.model(session), :picker)
      refute Model.open?(Session.model(session), :hover_popup)
    after
      Session.stop(session)
    end
  end

  test "wrapped facts share one action ID and the captured link opens the file switcher after resize" do
    session =
      Registry.drive("edit.modeline.inspect", rendering: :enabled, width: 80, height: 24)

    try do
      offered = inspection(session)
      file_id = link_id(offered, :buffer_list)
      session = Session.resize(session, 20, 4)
      session = select_target(session, :buffer_list)
      assert selected_visible?(session, file_id)

      # The terminal's continuation rows carry the same ID and do not become extra Tab stops.
      assert inspection(session).selected_link == file_id
      session = Session.press(session, "TAB")
      assert inspection(session).selected_link != file_id
      session = Session.press(session, "⇧TAB")
      assert selected_visible?(session, file_id)

      session = Session.press(session, "j")

      assert Enum.any?(Session.model(session).ui.hover_popup.content_lines, fn line ->
               Enum.any?(line.segments, &match?(%{style: {:link, ^file_id, false}}, &1))
             end)

      session = activate_link(session, offered, file_id)
      assert Model.open?(Session.model(session), :picker)
    after
      Session.stop(session)
    end
  end

  test "inspected review targets use the exact captured revision, not a fresh active-buffer motion" do
    session =
      Session.start(
        content: "abc\nseparator\ndef",
        review_edits: [
          {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
          {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
        ]
      )
      |> Session.press("gg")

    try do
      buffer = EditorCase.active_window_buffer(session.ctx)
      session = open_inspection(session)
      offer = inspection(session)
      id = link_id(offer, change_segment(session).target)
      session = activate_link(session, offer, id)
      assert Buffer.cursor(buffer) == {2, 0}

      session = session |> Session.press("gg") |> open_inspection()
      stale = inspection(session)
      id = link_id(stale, change_segment(session).target)
      assert {:ok, second, _, _} = Buffer.prepare_review(buffer, :latest)
      assert :ok = Buffer.decide_review(buffer, second, :keep)
      session = activate_link(session, stale, id)
      assert Buffer.cursor(buffer) == {0, 0}
      assert inspection(session).offer_id == stale.offer_id
    after
      Session.stop(session)
    end
  end

  defp open_inspection(session),
    do: Session.click(session, {:gui_action, {:execute_command, "inspect_modeline"}})

  defp link_id(popup, target) do
    Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
      match?({:modeline, %{segment: %{target: ^target}}}, HoverPopup.link_at(popup, id))
    end)
  end

  defp activate_link(session, popup, id),
    do: Session.click(session, {:gui_action, {:hover_open_action, popup.offer_id, {:link, id}}})

  defp select_target(session, target) do
    id = link_id(inspection(session), target)
    assert is_integer(id)

    Enum.reduce_while(1..tuple_size(inspection(session).links), session, fn _, acc ->
      next = Session.press(acc, "TAB")
      if inspection(next).selected_link == id, do: {:halt, next}, else: {:cont, next}
    end)
  end

  defp selected_visible?(session, id) do
    Enum.any?(Session.model(session).ui.hover_popup.content_lines, fn line ->
      Enum.any?(line.segments, &match?(%{style: {:link, ^id, true}}, &1))
    end)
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

  test "the mode pill teaches SPC only when it opens the Commands root" do
    session = Session.start() |> Session.open_file()

    mode = fn session ->
      session |> Session.model() |> Model.modeline_segments() |> Enum.find(&(&1.id == :mode))
    end

    assert %{target: :which_key_open, label: "Normal mode · Commands", key: "SPC"} =
             mode.(session)

    pending = Session.press(session, "SPC")
    assert %{target: :which_key_open, key: ""} = mode.(pending)

    picker = Session.press(pending, "f f")
    assert Model.open?(Session.model(picker), :picker)
    assert %{target: :which_key_open, key: ""} = mode.(picker)
  end

  test "pending r consumes SPC as replacement text, not Commands" do
    session = Session.start(content: "abc", initial_file: true, cursor: {0, 0})
    assert %{key: "SPC"} = mode_segment(session)

    pending = Session.press(session, "r")
    assert %{target: :which_key_open, key: ""} = mode_segment(pending)

    replaced = Session.press(pending, "SPC")
    assert EditorCase.buffer_content(replaced.ctx) == " bc"
    assert %{key: "SPC"} = mode_segment(replaced)
    refute Session.model(replaced).which_key
  end

  test "a focused tree teaches Commands only while browsing with an unclaimed SPC" do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})

    session =
      Session.start(directory_workspace: true, keymap_server: keymap) |> Session.open_file()

    tree = Session.press(session, "SPC o p")
    assert %{surface: :file_tree} = Session.model(tree).focus
    assert %{key: "SPC"} = mode_segment(tree)

    filtering = Session.press(tree, "/")
    assert %{target: :which_key_open, key: ""} = mode_segment(filtering)

    filtered = Session.press(filtering, "SPC")
    state = EditorCase.editor_state(filtered.ctx)
    assert %{filter: " "} = MingaEditor.State.FileTree.tree(state.workspace.file_tree)
    refute Session.model(filtered).which_key

    browsing = Session.press(filtered, "esc")
    assert %{key: "SPC"} = mode_segment(browsing)

    other = EditorCase.start_editor("body", project_root: tree.root)
    EditorCase.send_keys_sync(other, "<Space>op")
    assert %{visible?: true, focused?: true} = EditorCase.file_tree(other)

    :ok =
      Minga.Keymap.bind(
        keymap,
        {:file_tree, :normal},
        "SPC",
        :tree_toggle_help,
        "Tree help",
        []
      )

    rebound = Session.press(browsing, "j")
    assert %{target: :which_key_open, key: ""} = mode_segment(rebound)

    help = Session.press(rebound, "SPC")
    assert EditorCase.editor_state(help.ctx).workspace.file_tree.interaction == :help
    refute Session.model(help).which_key
    assert %{key: ""} = mode_segment(help)

    # The other editor still owns the ordinary leader binding, even while this tree uses Space for Help.
    other_state = EditorCase.send_keys_sync(other, "<Space>op")
    assert %{visible?: false} = EditorCase.file_tree(other)
    assert other_state.workspace.keymap_scope == :editor
    EditorCase.send_keys_sync(other, "i")
    assert EditorCase.editor_mode(other) == :insert
  end

  test "CUA document Space is not a Commands shortcut" do
    options = start_supervised!({Minga.Config.Options, name: nil})
    Minga.Config.Options.set(options, :space_leader, :off)
    ctx = EditorCase.start_editor("abc", editing_model: :cua, options_server: options)
    state = EditorCase.editor_state(ctx)

    data =
      state
      |> MingaEditor.StatusBar.Data.from_state()
      |> MingaEditor.StatusBar.Data.with_modeline_segments(state.appearance.theme)

    segments = data.common.status.modeline_segments

    assert %{target: :which_key_open, key: ""} =
             Enum.find(segments.left ++ segments.right, &(&1.id == :mode))

    EditorCase.send_key_sync(ctx, ?\s)
    assert EditorCase.buffer_content(ctx) == " abc"
  end

  defp mode_segment(session) do
    session |> Session.model() |> Model.modeline_segments() |> Enum.find(&(&1.id == :mode))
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
