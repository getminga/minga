defmodule MingaEditor.Integration.ModelineClickTest do
  @moduledoc """
  A modeline segment's click does what its key does: the frontend sends the segment's target as a GUI `execute_command`, and the running editor handles it as the key would.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.Router
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.StatusBar.Data

  test "the keyboard and More inspect the same rich facts without losing a visual selection" do
    session =
      Registry.drive("edit.modeline.essential",
        rendering: :disabled,
        fixture_files: [],
        width: 80,
        height: 24,
        parser_manager: nil
      )

    try do
      visual = Session.press(session, "v l")
      before = Session.model(visual)
      before_cursor = visual.ctx |> EditorCase.active_window_buffer() |> Buffer.cursor()
      assert before.mode == :visual

      keyboard = Session.press(visual, "SPC h m")

      assert %{focused?: true} =
               Minga.Test.Storyboard.Model.popover_card(Session.model(keyboard), :hover)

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
      assert pointer.ctx |> EditorCase.active_window_buffer() |> Buffer.cursor() == before_cursor
      assert restored.ui.status_bar.data.selection == before.ui.status_bar.data.selection
    after
      Session.stop(session)
    end
  end

  defp inspection(session),
    do: EditorCase.editor_state(session.ctx).shell_runtime.state.hover_popup

  @tag :tmp_dir
  test "clicking the file segment opens the switcher, as SPC , does", %{tmp_dir: root} do
    editor =
      EditorCase.start_editor("body",
        file_path: Path.join(root, "source.txt"),
        rendering: :disabled
      )

    state = EditorCase.editor_state(editor)
    data = state |> Data.from_state() |> Data.with_modeline_segments(state.appearance.theme)
    %{left: left, right: right} = data.common.status.modeline_segments
    file = Enum.find(left ++ right, &(&1.id == :filename))
    assert %{target: :buffer_list, key: "SPC ,"} = file
    refute EditorCase.picker_state(editor)

    EditorCase.send_gui_action_sync(editor, {:execute_command, Atom.to_string(file.target)})
    assert %{title: title} = EditorCase.picker_state(editor)

    EditorCase.send_keys_sync(editor, "<Esc>")
    refute EditorCase.picker_state(editor)
    EditorCase.send_keys_sync(editor, "<Space>,")
    assert %{title: ^title} = EditorCase.picker_state(editor)
  end

  test "essential modeline facts keep their targets, selection and focus across compact resize" do
    session =
      Registry.drive("edit.modeline.essential",
        rendering: :enabled,
        fixture_files: [],
        width: 150,
        height: 38,
        parser_manager: nil
      )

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

      assert after_resize.window.text_cols < before.window.text_cols
      assert after_resize.mode == :visual
      assert after_resize.focus == before.focus
      assert after_resize.window.cursor == before.window.cursor
      assert after_resize.ui.status_bar.data.selection == before.ui.status_bar.data.selection

      for id <- [:needs_you, :filename, :change, :minga, :errors, :problem] do
        assert %{id: ^id} = fact = Enum.find(Model.modeline_segments(before), &(&1.id == id))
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

  test "the working modeline follows the real change, task, and source across compact resize" do
    session =
      Registry.drive("edit.working",
        rendering: :enabled,
        fixture_files: [Session.default_file()],
        width: 120,
        height: 40,
        parser_manager: nil
      )

    try do
      before = Session.model(session)
      facts = Map.new(Model.modeline_segments(before), &{&1.id, &1})
      assert %{text: "Minga's edit 1 of 2"} = facts.change

      assert %{text: "1 working", target: {:open_agent_conversation, "limits"}} =
               facts.minga

      compact = Session.resize(session, 80, 24)
      compact_facts = Map.new(Model.modeline_segments(Session.model(compact)), &{&1.id, &1})

      assert Map.take(compact_facts, [:mode, :filename, :change, :needs_you, :minga]) ==
               Map.take(facts, [:mode, :filename, :change, :needs_you, :minga])

      next = Session.press(compact, "] h")
      assert %{text: "Minga's edit 2 of 2"} = change_segment(next)
      first = Session.press(next, "[ h")
      assert %{text: "Minga's edit 1 of 2"} = change_segment(first)
      next = Session.click(first, {:gui_action, {:execute_command, encoded_review_target(first)}})
      assert %{text: "Minga's edit 2 of 2"} = change_segment(next)

      source = Session.model(next)
      inspected = Session.press(next, "SPC h m")
      assert HoverPopup.copy_text(inspection(inspected)) =~ facts.minga.label
      restored = Session.model(Session.press(inspected, "esc"))
      assert restored.focus == source.focus
      assert restored.window.cursor == source.window.cursor

      companion = Path.join(session.root, "lib/ledger/search/companion.ex")

      other =
        next
        |> Session.press(":")
        |> Session.paste("e #{companion}")
        |> Session.press("↩")
        |> Session.settle()

      other_facts = Map.new(Model.modeline_segments(Session.model(other)), &{&1.id, &1})
      refute Map.has_key?(other_facts, :change)

      assert %{
               text: "1 working",
               target: {:open_agent_conversation, "limits"}
             } = other_facts.minga

      opened =
        Session.click(
          other,
          {:gui_action, {:execute_command, "open_agent_conversation:limits"}}
        )

      assert MingaEditor.State.Conversations.focused_id(EditorCase.editor_state(opened.ctx)) ==
               "limits"

      # Inside the conversation, the modeline names the chat and clicking working opens Agents (never closes the chat).
      chat_facts = Map.new(Model.modeline_segments(Session.model(opened)), &{&1.id, &1})
      assert %{text: "Update the usage limit"} = chat_facts.filename
      assert %{text: "1 working", target: :agent_tasks, key: "SPC a l"} = chat_facts.minga

      # Even a stale open_agent_conversation click while already focused never closes the conversation.
      still_open =
        Session.click(
          opened,
          {:gui_action, {:execute_command, "open_agent_conversation:limits"}}
        )

      assert MingaEditor.State.Conversations.focused_id(EditorCase.editor_state(still_open.ctx)) ==
               "limits"

      with_drawer = Session.click(still_open, {:gui_action, {:execute_command, "agent_tasks"}})
      sidebar = Minga.Test.Storyboard.Model.sessions_sidebar(Session.model(with_drawer))
      assert sidebar != nil and sidebar.offer > 0
      assert sidebar.focused?
    after
      Session.stop(session)
    end
  end

  test "the change segment jumps to the next review head and never retargets a stale click" do
    session =
      Session.start(
        rendering: :disabled,
        fixture_files: [],
        parser_manager: nil,
        file_name: "review.txt",
        content: "abc\nseparator\ndef",
        review_edits: [
          {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
          {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
        ]
      )
      |> Session.press("gg")

    buffer = EditorCase.active_window_buffer(session.ctx)

    assert %{text: "Minga's edit 1 of 2", key: "]h"} = change_segment(session)
    target = encoded_review_target(session)
    click = {:gui_action, {:execute_command, target}}

    session = Session.click(session, click)
    assert Buffer.cursor(buffer) == {2, 0}
    assert %{text: "Minga's edit 2 of 2"} = change_segment(session)

    keep_and_wait(session, buffer, "gg:Minga keep<CR>")
    refute change_segment(session)
    Session.click(session, click)
    assert Buffer.cursor(buffer) == {0, 0}
  end

  test "source actions decide the same exact changes from the keyboard, modeline, and Act menu" do
    # Only Reject needs a dirty-file case. All three routes dispatch the same confirmation workflow.
    for {path, unsaved?} <- [keyboard: false, pointer: false, act_menu: true] do
      session =
        Session.start(
          rendering: :disabled,
          fixture_files: [],
          parser_manager: nil,
          file_name: "review.txt",
          content: "abc\nhuman\ndef",
          review_edits: [
            {{0, 0}, 3, "ABC", EditSource.minga("task", "first")},
            {{1, 0}, 5, "HUMAN", EditSource.user()},
            {{2, 0}, 3, "DEF", EditSource.minga("task", "second")}
          ],
          save_review_edits?: not unsaved?
        )
        |> Session.press("gg")

      try do
        buffer = EditorCase.active_window_buffer(session.ctx)

        if unsaved? do
          assert {:ok, _} = Buffer.set_option(buffer, :trim_trailing_whitespace, true)
          Buffer.move_to(buffer, {1, 5})
          Buffer.insert_text(buffer, "  ")
          Buffer.move_to(buffer, {0, 0})
          Session.press(session, [])
        end

        {inspected, first_reject} = source_action(session, :review_reject)
        Session.press(inspected, "esc")
        assert %{text: "Minga's edit 1 of 2"} = change_segment(session)

        opened = source_gesture(session, path, "g.", :review_diff)
        assert Model.open?(Session.model(opened), :act_menu)
        diff = Session.press(opened, "=")
        assert Model.open?(Session.model(diff), :hover_popup)
        assert Buffer.cursor(buffer) == {0, 0}
        closed = Session.press(diff, "esc")
        assert Buffer.cursor(buffer) == {0, 0}

        second = source_gesture(closed, path, "] h", :review_next)
        assert %{text: "Minga's edit 2 of 2"} = change_segment(second)
        assert Buffer.cursor(buffer) == {2, 0}

        # The pointer action from the former cursor must not reject the second change.
        second = Session.click(second, {:gui_action, first_reject})

        assert Buffer.content(buffer) ==
                 if(unsaved?, do: "ABC\nHUMAN  \nDEF", else: "ABC\nHUMAN\nDEF")

        version = Buffer.version(buffer)
        rejected = source_gesture(second, path, "SPC a d", :review_reject)

        rejected =
          if unsaved? do
            assert MingaEditor.PromptUI.open?(EditorCase.editor_state(rejected.ctx))
            Session.press(rejected, "y")
          else
            rejected
          end

        assert Buffer.version(buffer) > version
        refute Buffer.dirty?(buffer)
        assert File.read!(Buffer.file_path(buffer)) == "ABC\nHUMAN\ndef"
        assert Buffer.content(buffer) == "ABC\nHUMAN\ndef"

        human = Session.press(rejected, "g g j")
        refute change_segment(human)
        absent = Session.click(human, {:gui_action, {:execute_command, "inspect_modeline"}})
        refute HoverPopup.copy_text(inspection(absent)) =~ "Show Diff in the Act menu"
        Session.press(absent, "esc")

        first = Session.press(human, "g g")
        Minga.Events.subscribe(:buffer_review_changed, registry: session.ctx.events_registry)
        kept = source_gesture(first, path, "SPC a y", :review_keep)

        assert_receive {:minga_event, :buffer_review_changed,
                        %Minga.Events.BufferEvent{buffer: ^buffer}}

        assert Buffer.content(buffer) == "ABC\nHUMAN\ndef"
        assert Buffer.cursor(buffer) == {0, 0}
        refute change_segment(kept)
      after
        Session.stop(session)
      end
    end
  end

  @tag :tmp_dir
  test "a presented reject reports a stale window or mode without changing the file", %{
    tmp_dir: root
  } do
    {normal, target} = presented_reject(root)
    assert {:in_file_review, :reject, window, buffer, _, _, _, _} = target

    other_window =
      normal
      |> MingaEditor.Commands.Movement.execute(:split_vertical)
      |> MingaEditor.Commands.Movement.execute(:window_right)

    assert other_window.workspace.windows.active != window
    assert other_window.workspace.buffers.active == buffer

    insert = Router.dispatch(normal, ?i, 0)
    assert insert.workspace.editing.mode == :insert

    for stale <- [other_window, insert] do
      refused = GuiActionHandler.execute_modeline_target(stale, target)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(refused) ==
               "The change moved. Inspect it again."

      assert Buffer.content(buffer) == "ABC"
      assert File.read!(Buffer.file_path(buffer)) == "abc"
    end
  end

  test "source inspection teaches only active CUA and rebound Vim keys" do
    for model <- [:cua, :vim] do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil}, id: model)

      if model == :vim do
        :ok = Minga.Keymap.bind(keymap, :normal, "SPC a y", :agent_abort, "Stop", [])
        :ok = Minga.Keymap.bind(keymap, :normal, "SPC a k", :keep_minga_change, "Keep", [])
      else
        :ok = Minga.Keymap.bind(keymap, {:editor, :cua}, "C-k", :keep_minga_change, "Keep", [])
      end

      session =
        Session.start(
          rendering: :disabled,
          fixture_files: [],
          parser_manager: nil,
          file_name: "review.txt",
          content: "abc",
          review_edits: [{{0, 0}, 3, "ABC", EditSource.minga("task", "first")}],
          editing_model: model,
          options: [space_leader: :off],
          keymap_server: keymap
        )

      try do
        Buffer.move_to(EditorCase.active_window_buffer(session.ctx), {0, 0})
        Session.press(session, [])
        inspected = Session.click(session, {:gui_action, {:execute_command, "inspect_modeline"}})
        text = HoverPopup.copy_text(inspection(inspected))
        assert text =~ if(model == :vim, do: "Keep · SPC a k", else: "Keep · C-k")
        refute text =~ "Keep · SPC a y"

        if model == :cua do
          refute text =~ "]h"
          refute text =~ "g."
          refute text =~ "Reject · SPC a d"
        end

        Session.press(inspected, "esc")

        Call.replace_state(
          session.ctx.editor,
          &MingaEditor.Shell.Traditional.CodeHoverWorkflow.open_cursor/1
        )

        Session.press(session, [])
        hover = Minga.Test.Storyboard.Model.popover_card(Session.model(session), :hover)
        actions = Minga.Test.Storyboard.Model.popover_action(hover, "actions")
        assert actions.key == if(model == :vim, do: "g.", else: "C-.")

        assert HoverPopup.copy_text(inspection(session)) =~
                 if(model == :vim, do: "SPC a k keep", else: "C-k keep")

        opened =
          Session.click(session, {:gui_action, {:surface_action, 128, hover.offer, "actions", 0}})

        menu = Session.model(opened).ui.act_menu
        assert [%{hint: keep}, %{hint: reject}] = menu.lead
        assert keep == if(model == :vim, do: "SPC a k", else: "C-k")
        assert reject == if(model == :vim, do: "SPC a d", else: "")

        if model == :cua do
          refute Enum.any?(menu.rows, &String.starts_with?(&1.hint, "SPC"))
        end
      after
        Session.stop(session)
      end
    end
  end

  defp source_gesture(session, :keyboard, keys, _id), do: Session.press(session, keys)

  defp source_gesture(session, :act_menu, _keys, :review_reject) do
    opened = source_gesture(session, :pointer, "g.", :review_diff)
    menu = Session.model(opened).ui.act_menu
    reject = Enum.find(menu.lead, &String.starts_with?(&1.label, "Reject"))
    Session.click(opened, {:gui_action, {:act_menu_action, menu.id, reject.id}})
  end

  defp source_gesture(session, :act_menu, keys, id),
    do: source_gesture(session, :pointer, keys, id)

  defp source_gesture(session, :pointer, _keys, id) do
    {session, action} = source_action(session, id)
    Session.click(session, {:gui_action, action})
  end

  defp source_action(session, id) do
    session = Session.click(session, {:gui_action, {:execute_command, "inspect_modeline"}})
    popup = inspection(session)

    index =
      popup.links
      |> Tuple.to_list()
      |> Enum.find_index(fn {_, _, {:modeline, %{segment: segment}}} -> segment.id == id end)

    {session, {:surface_action, 128, popup.offer_id, "link", index + 2}}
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

  @tag :tmp_dir
  test "a presented reject rejects an edit+undo that aliases Buffer.version back to the presented revision",
       %{tmp_dir: root} do
    {state, target} = presented_reject(root)
    buffer = state.workspace.buffers.active
    {ver0, seq0} = Buffer.sync_revision(buffer)

    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.undo(buffer)
    {^ver0, seq_after} = Buffer.sync_revision(buffer)
    assert seq_after > seq0

    refused = GuiActionHandler.execute_modeline_target(state, target)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(refused) ==
             "The change moved. Inspect it again."

    assert Buffer.content(buffer) == "ABC"
    assert File.read!(Buffer.file_path(buffer)) == "abc"
  end

  defp presented_reject(root) do
    path = Path.join(root, "review.txt")
    File.write!(path, "abc")
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Minga.Events, name: events})

    buffer =
      start_supervised!({BufferProcess, file_path: path, swap_dir: nil, events_registry: events})

    assert {:ok, _} =
             BufferProcess.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 0},
               3,
               "ABC",
               EditSource.minga("task", "first")
             )

    :ok = Buffer.move_to(buffer, {0, 0})
    state = TestHelpers.gui_state(buffer: buffer, rendering: :disabled, port_manager: nil)
    inspected = GuiActionHandler.dispatch(state, {:execute_command, "inspect_modeline"})

    assert [{_, _, {:modeline, %{segment: %{target: target}}}}] =
             Enum.filter(Tuple.to_list(inspected.shell_runtime.state.hover_popup.links), fn
               {_, _, {:modeline, %{segment: %{id: :review_reject}}}} -> true
               _ -> false
             end)

    {Router.dispatch(inspected, 27, 0), target}
  end

  defp encoded_review_target(session) do
    model = Session.model(session)
    packet = StatusBarEncoder.encode_command(model.ui.status_bar)

    [target] =
      Regex.run(~r/next_minga_change_at:\d+:<\d+\.\d+\.\d+>:\d+:\d+:\d+:\d+/, packet)

    target
  end
end
