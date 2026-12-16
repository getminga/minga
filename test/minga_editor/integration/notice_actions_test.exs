defmodule MingaEditor.Integration.NoticeActionsTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Keymap.Active
  alias Minga.Test.Call
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data

  for {scenario, method, chord} <- [
        {"code.actions.none", "textDocument/codeAction", "SPC a ?"},
        {"code.references.none", "textDocument/references", "SPC c d"}
      ],
      gesture <- [:keyboard, :pointer] do
    test "#{scenario} runs the same recovery by #{gesture} on the requesting source" do
      session = Registry.drive(unquote(scenario), rendering: :disabled, width: 80, height: 24)

      try do
        buffer = active_window_buffer(session.ctx)
        content = Buffer.content(buffer)
        {line, col} = Buffer.cursor(buffer)
        uri = Minga.LSP.SyncServer.path_to_uri(Buffer.file_path(buffer))
        position = %{"line" => line, "character" => col}
        method = unquote(method)

        assert_receive {:storyboard_lsp_request, ^buffer, ^method,
                        %{"textDocument" => %{"uri" => ^uri}} = params}

        case method do
          "textDocument/codeAction" ->
            assert params["range"] == %{"start" => position, "end" => position}

          "textDocument/references" ->
            assert params["position"] == position
        end

        [action] = Session.model(session).ui.status_bar.data.message_actions
        assert action.key == unquote(chord)

        session =
          case unquote(gesture) do
            :keyboard -> Session.press(session, unquote(chord))
            :pointer -> Session.click(session, {:gui_action, {:execute_command, action.id}})
          end

        case method do
          "textDocument/codeAction" ->
            ask =
              editor_state(session.ctx).shell_runtime.state
              |> MingaEditor.Shell.Traditional.State.inline_asks()
              |> MingaEditor.State.InlineAsk.active(buffer)

            assert %{anchor_line: ^line, phase: :input} = ask
            assert ask.context_text == Buffer.content_on_lines(buffer, line, line)
            refute_receive {:storyboard_lsp_request, ^buffer, _, _}, 0

          "textDocument/references" ->
            assert_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition",
                            %{"textDocument" => %{"uri" => ^uri}, "position" => ^position}}

            definition = Session.fixture_position(Session.default_file(), 404, "normalize_path")

            wait_until(session.ctx, fn _ -> Buffer.cursor(buffer) == definition end,
              observe: [buffer]
            )
        end

        assert Buffer.content(buffer) == content
      after
        Session.stop(session)
      end
    end
  end

  test "the notice action projection does not read the source buffer while rendering" do
    session = Registry.drive("code.actions.none", rendering: :disabled)

    try do
      buffer = active_window_buffer(session.ctx)
      state = editor_state(session.ctx)
      [action] = Session.model(session).ui.status_bar.data.message_actions

      :ok = :sys.suspend(buffer)

      try do
        assert Data.notice_actions(state) == [action]
      after
        :ok = :sys.resume(buffer)
      end
    after
      Session.stop(session)
    end
  end

  test "cursor-moving scroll retires direct offers and rejects inspected offers" do
    for scenario <- ["code.actions.none", "code.references.none"],
        path <- [:direct, :inspected] do
      session = Registry.drive(scenario, rendering: :disabled)

      try do
        buffer = active_window_buffer(session.ctx)
        [action] = Session.model(session).ui.status_bar.data.message_actions
        original = Buffer.cursor(buffer)

        session =
          if path == :inspected do
            opened =
              Session.click(
                session,
                {:gui_action, {:execute_command, "notice_details:" <> action.id}}
              )

            assert Session.model(opened).ui.picker.visible?
            opened
          else
            session
          end

        session = Session.click(session, {:gui_action, {:execute_command, "half_page_down"}})
        cursor = Buffer.cursor(buffer)
        refute cursor == original
        assert Session.model(session).ui.status_bar.data.message_actions == []

        session =
          case path do
            :direct ->
              Session.click(session, {:gui_action, {:execute_command, action.id}})

            :inspected ->
              assert Session.model(session).ui.picker.visible?
              Session.press(session, "↩")
          end

        assert Buffer.cursor(buffer) == cursor
        refute_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition", _}, 0

        assert editor_state(session.ctx).shell_runtime.state
               |> MingaEditor.Shell.Traditional.State.inline_asks()
               |> MingaEditor.State.InlineAsk.active(buffer) == nil
      after
        Session.stop(session)
      end
    end
  end

  test "old empty reference and action offers cannot run after moving the source cursor" do
    for scenario <- ["code.actions.none", "code.references.none"], move <- [:key, :pointer] do
      session = Registry.drive(scenario, rendering: :disabled)

      try do
        buffer = active_window_buffer(session.ctx)
        [action] = Session.model(session).ui.status_bar.data.message_actions
        original = Buffer.cursor(buffer)

        session =
          case move do
            :key -> Session.press(session, "j")
            :pointer -> Session.click(session, {:mouse, 0, 15})
          end

        cursor = Buffer.cursor(buffer)
        refute cursor == original
        session = Session.click(session, {:gui_action, {:execute_command, action.id}})

        assert Buffer.cursor(buffer) == cursor
        refute_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition", _}, 0

        assert editor_state(session.ctx).shell_runtime.state
               |> MingaEditor.Shell.Traditional.State.inline_asks()
               |> MingaEditor.State.InlineAsk.active(buffer) == nil
      after
        Session.stop(session)
      end
    end
  end

  @tag :tmp_dir
  test "empty offers cannot run after a GUI-opened file changes the source or an external edit changes its revision",
       %{tmp_dir: dir} do
    other = Path.join(dir, "other.txt")
    File.write!(other, "unrelated source\n")

    for scenario <- ["code.actions.none", "code.references.none"],
        change <- [:open_file, :external_edit] do
      session = Registry.drive(scenario, rendering: :disabled)

      try do
        buffer = active_window_buffer(session.ctx)
        [action] = Session.model(session).ui.status_bar.data.message_actions
        notice = editor_state(session.ctx).shell_runtime.state.notice
        cursor = Buffer.cursor(buffer)
        version = Buffer.version(buffer)
        sequence = Buffer.cursor_context(buffer).sequence

        assert {^buffer, {^version, ^sequence}, ^cursor, _tab} = notice.action_source

        session =
          case change do
            :open_file ->
              opened = Session.click(session, {:gui_action, {:open_file, other}})
              refute active_window_buffer(opened.ctx) == buffer
              opened

            :external_edit ->
              Buffer.insert_text(buffer, "changed ")
              Buffer.move_to(buffer, cursor)
              assert Buffer.version(buffer) != version
              assert Buffer.cursor(buffer) == cursor
              Session.settle(session)
          end

        state = editor_state(session.ctx)
        assert Data.notice_actions(state) == []
        assert NoticeWorkflow.presented_action(state, action.id) == nil

        active = active_window_buffer(session.ctx)
        active_cursor = Buffer.cursor(active)
        session = Session.click(session, {:gui_action, {:execute_command, action.id}})
        assert Buffer.cursor(active) == active_cursor
        refute_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition", _}, 0

        assert editor_state(session.ctx).shell_runtime.state.notice.id ==
                 state.shell_runtime.state.notice.id

        assert editor_state(session.ctx).shell_runtime.state
               |> MingaEditor.Shell.Traditional.State.inline_asks()
               |> MingaEditor.State.InlineAsk.active(active) == nil
      after
        Session.stop(session)
      end
    end
  end

  test "an inspected reference offer cannot navigate after an external edit" do
    session = Registry.drive("code.references.none", rendering: :disabled)

    try do
      buffer = active_window_buffer(session.ctx)
      cursor = Buffer.cursor(buffer)
      [action] = Session.model(session).ui.status_bar.data.message_actions

      session =
        Session.click(session, {:gui_action, {:execute_command, "notice_details:" <> action.id}})

      assert Session.model(session).ui.picker.visible?
      Buffer.insert_text(buffer, "changed ")
      Buffer.move_to(buffer, cursor)
      session = Session.press(session, "↩")
      refute Session.model(session).ui.picker.visible?
      assert Buffer.cursor(buffer) == cursor
      refute_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition", _}, 0
    after
      Session.stop(session)
    end
  end

  test "unavailable reference recovery searches the exact word by key or pointer" do
    for gesture <- [:keyboard, :pointer] do
      session =
        Registry.drive("code.references.no_server", rendering: :disabled, width: 80, height: 24)

      try do
        buffer = active_window_buffer(session.ctx)
        assert Minga.LSP.SyncServer.clients_for_buffer(buffer) == []
        [action] = Session.model(session).ui.status_bar.data.message_actions
        assert action.key == "SPC s p"

        session =
          case gesture do
            :keyboard -> Session.press(session, action.key)
            :pointer -> Session.click(session, {:gui_action, {:execute_command, action.id}})
          end

        assert %{visible?: true, title: "Search project", query: "normalize_path"} =
                 Session.model(session).ui.picker
      after
        Session.stop(session)
      end
    end
  end

  test "inspecting a presented notice exposes its full explanation and runs the exact recovery" do
    session = Registry.drive("search.buffer.no_results", rendering: :disabled)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions
      details = {:gui_action, {:execute_command, "notice_details:" <> action.id}}
      session = Session.click(session, details)
      picker = Session.model(session).ui.picker
      assert picker.visible?
      assert picker.empty.title == "No matches for “limit_lable” in this buffer"
      assert [%{label: "search the project", annotation: "SPC s p"}] = picker.items

      session = Session.press(session, "↩")

      assert %{visible?: true, title: "Search project", query: "limit_lable"} =
               Session.model(session).ui.picker
    after
      Session.stop(session)
    end
  end

  test "failed search closes its prompt and both offered routes reuse the exact query" do
    for route <- [:keyboard, :pointer] do
      session = Registry.drive("search.buffer.no_results", rendering: :disabled)

      try do
        before = Session.model(session)
        buffer = active_window_buffer(session.ctx)
        before_cursor = Buffer.cursor(buffer)
        refute before.ui.minibuffer.visible?
        assert before.mode == :normal
        assert before.focus.surface == :editor

        session = Session.press(session, "esc")
        after_escape = Session.model(session)
        refute after_escape.ui.minibuffer.visible?
        assert after_escape.focus.surface == :editor
        assert Buffer.cursor(buffer) == before_cursor

        session = Session.press(session, "j")
        assert elem(Buffer.cursor(buffer), 0) == elem(before_cursor, 0) + 1

        session = Session.press(session, "/limit_lable ↩")
        [action] = Session.model(session).ui.status_bar.data.message_actions

        session =
          case route do
            :keyboard -> Session.press(session, "SPC s p")
            :pointer -> Session.click(session, {:gui_action, {:execute_command, action.id}})
          end

        assert %{visible?: true, title: "Search project", query: "limit_lable"} =
                 Session.model(session).ui.picker
      after
        Session.stop(session)
      end
    end
  end

  test "combined More admits the exact recovery, retains modeline facts and opens the notice by keyboard after resize" do
    session = Registry.drive("edit.modeline.notice", rendering: :enabled, width: 80, height: 24)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions
      session = Session.resize(session, 20, 24)

      session =
        Session.click(
          session,
          {:gui_action, {:execute_command, "inspect_modeline_notice:" <> action.id}}
        )

      popup = editor_state(session.ctx).shell_runtime.state.hover_popup
      text = MingaEditor.HoverPopup.copy_text(popup)
      assert text =~ "Notice and next steps: No matches for “limit_lable” in this buffer"
      assert text =~ "1 agent needs you"
      assert text =~ "distinct_directory_with_a_very_long_identity"
      assert text =~ "Config"

      # A later search offer must not be consumed by the retained notice.
      Call.replace_state(session.ctx.editor, fn state ->
        search =
          SearchData.offer_project_query(
            state.workspace.search,
            "different_query",
            System.monotonic_time(:millisecond)
          )

        %{state | workspace: SessionState.set_search(state.workspace, search)}
      end)

      session = Session.resize(session, 80, 24)
      session = Session.press(session, "TAB ↩")

      assert Session.model(session).ui.picker.empty.title ==
               "No matches for “limit_lable” in this buffer"

      session = Session.press(session, "↩")

      assert %{visible?: true, title: "Search project", query: "limit_lable"} =
               Session.model(session).ui.picker

      search = editor_state(session.ctx).workspace.search

      assert {"different_query", _} =
               SearchData.take_project_offer(search, System.monotonic_time(:millisecond))
    after
      Session.stop(session)
    end
  end

  test "blocked Review teaches and executes the captured Reject shortcut" do
    editor = blocked_review_editor(:disabled)

    assert [
             %{label: "Reject", key: "SPC a d"},
             %{label: "Keep", key: "SPC a y"}
           ] = Data.notice_actions(editor_state(editor))

    send_keys_sync(editor, " ad")
    assert buffer_content(editor) == "hello world"
    assert :empty = Buffer.prepare_review(editor.buffer, :latest)
  end

  test "pointer inspection and picker activation apply the original blocker" do
    editor = blocked_review_editor(:enabled)
    [reject, keep] = Data.notice_actions(editor_state(editor))
    assert [reject.key, keep.key] == ["SPC a d", "SPC a y"]

    popup = open_blocked_inspection(editor, reject.id)
    send_gui_action(editor, {:hover_open_action, popup.offer_id, {:link, 2}})

    assert {[
              %{label: "Reject", annotation: "SPC a d"},
              %{label: "Keep", annotation: "SPC a y"}
            ], _} = MingaEditor.UI.Picker.visible_items(picker_state(editor))

    click_reject(editor)
    assert buffer_content(editor) == "hello world"
    assert NoticeWorkflow.message(editor_state(editor)) == "Rejected the blocking Minga change"
    assert :empty = Buffer.prepare_review(editor.buffer, :latest)
  end

  defp click_reject(editor) do
    {:picker, %{picker_ui: %{activation_offer: offer}}} =
      editor_state(editor).shell_runtime.state.modal

    {id, _, _} =
      Enum.find(MingaEditor.State.Picker.ActivationOffer.offered_items(offer), fn {_, _, item} ->
        item.label == "Reject"
      end)

    send_gui_action(editor, {:picker_item_activate, offer.generation, id})
  end

  defp open_blocked_inspection(editor, action_id) do
    send_resize(editor, 20, 24)
    send_gui_action(editor, {:execute_command, "inspect_modeline_notice:" <> action_id})
    popup = editor_state(editor).shell_runtime.state.hover_popup
    assert {:modeline, {:notice, _}} = MingaEditor.HoverPopup.link_at(popup, 2)
    popup
  end

  defp blocked_review_editor(rendering) do
    keymap = start_supervised!({Active, name: nil})
    options = start_supervised!({Minga.Config.Options, name: nil})

    editor =
      start_editor("",
        options_server: options,
        keymap_server: keymap,
        rendering: rendering,
        width: 80,
        height: 24
      )

    assert :ok = Buffer.insert_text(editor.buffer, "hello world")

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               editor.buffer,
               Buffer.version(editor.buffer),
               {0, 6},
               5,
               "there",
               EditSource.minga("t", "s1")
             )

    send_keys_sync(editor, "u")
    assert NoticeWorkflow.message(editor_state(editor)) == "Undo blocked: Minga t/s1"
    editor
  end

  @tag :tmp_dir
  test "restored actions stay ordered without CUA leader hints and work through combined inspection",
       %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "mix.exs"), "defmodule NoticeFixture.MixProject do\nend\n")
    file = Path.join(root, "project_search.txt")
    File.write!(file, "fixture\n")
    sessions = Path.join(dir, "sessions")

    snapshot = %Minga.Session.Snapshot{
      version: 2,
      project_root: root,
      active_file: file,
      buffers: [%Minga.Session.BufferEntry{file: file}],
      layout: {:pane, %Minga.Session.Pane{file: file}},
      active_pane: 0
    }

    :ok = Minga.Session.save(snapshot, session_dir: sessions, project_root: root)
    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :space_leader, :off)

    editor =
      start_editor("",
        empty: true,
        project_root: root,
        session_dir: sessions,
        editing_model: :cua,
        options_server: options,
        rendering: :disabled,
        width: 80,
        height: 24
      )

    state = wait_until(editor, &match?([_], &1.workspace.buffers.list))

    assert [
             %{id: fresh, key: "", label: "start fresh"},
             %{key: "", label: "project home"}
           ] = MingaEditor.StatusBar.Data.notice_actions(state)

    send_gui_action_sync(editor, {:execute_command, "inspect_modeline_notice:" <> fresh})
    popup = editor_state(editor).shell_runtime.state.hover_popup
    send_gui_action_sync(editor, {:hover_open_action, popup.offer_id, {:link, 2}})

    assert {[
              %{label: "start fresh", annotation: ""},
              %{label: "project home", annotation: ""}
            ], 0} =
             MingaEditor.UI.Picker.visible_items(picker_state(editor))

    send_keys_sync(editor, "<CR>")
    assert MingaEditor.Handlers.BufferRegistry.buffer_inventory(editor_state(editor)) == []
  end

  test "empty action and reference offers invalidate when edit plus undo aliases version at a higher sequence" do
    for scenario <- ["code.actions.none", "code.references.none"] do
      session = Registry.drive(scenario, rendering: :disabled)

      try do
        buffer = active_window_buffer(session.ctx)
        [action] = Session.model(session).ui.status_bar.data.message_actions
        cursor = Buffer.cursor(buffer)
        %{version: original_version, sequence: original_sequence} = Buffer.cursor_context(buffer)

        # Edit then undo to return content/cursor/version back to original_version while sequence advances.
        :ok = Buffer.insert_text(buffer, "x")
        :ok = Buffer.undo(buffer)
        :ok = Buffer.move_to(buffer, cursor)
        session = Session.settle(session)

        %{version: current_version, sequence: current_sequence} = Buffer.cursor_context(buffer)
        assert current_version == original_version
        assert current_sequence > original_sequence

        state = editor_state(session.ctx)
        assert Data.notice_actions(state) == []
        assert NoticeWorkflow.presented_action(state, action.id) == nil

        clicked = Session.click(session, {:gui_action, {:execute_command, action.id}})
        refute_receive {:storyboard_lsp_request, ^buffer, "textDocument/definition", _}, 0

        assert editor_state(clicked.ctx).shell_runtime.state
               |> MingaEditor.Shell.Traditional.State.inline_asks()
               |> MingaEditor.State.InlineAsk.active(buffer) == nil
      after
        Session.stop(session)
      end
    end
  end
end
