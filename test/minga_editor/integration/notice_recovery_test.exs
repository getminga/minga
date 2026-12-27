defmodule MingaEditor.Integration.NoticeRecoveryTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.ProjectSearchStub
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.Ordered
  alias MingaEditor.MinibufferData
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.InlineAsk
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.UI.Picker
  alias MingaEditor.Window

  @sync __MODULE__.Sync
  @sync_table __MODULE__.Clients
  @source_position {2, 4}
  @lsp_position %{"line" => 2, "character" => 4}
  @definition_position {24, 2}
  @failed_query "limit_lable"
  @failed_search "No matches for “#{@failed_query}” in this buffer"
  @recovery_source "Workspace\n\n  normalize_path\n" <>
                     String.duplicate("body\n", 21) <>
                     "  normalize_path definition\n" <>
                     String.duplicate("body\n", 21)

  setup_all do
    WorkspaceLsp.start_private!(__MODULE__, @sync, @sync_table)
  end

  @tag :tmp_dir
  test "empty code actions offer Ask by key and pointer, but not after scrolling or opening another file",
       %{tmp_dir: dir} do
    editor = start_recovery_editor(dir)
    WorkspaceLsp.attach_for_worker_replies(@sync_table, editor.buffer)
    source_line = Buffer.content_on_lines(editor.buffer, 2, 2)

    for route <- [:keyboard, :pointer] do
      action = request_code_actions(editor)
      state = activate(editor, route, action, "<SPC>a?")
      assert_no_lsp_request(state, editor.buffer)
      assert %{anchor_line: 2, phase: :input, context_text: ^source_line} = active_ask(editor)
      assert buffer_content(editor) == @recovery_source
      send_keys_sync(editor, "<Esc>")
      assert active_ask(editor) == nil
    end

    action = request_code_actions(editor)
    state = send_gui_action_sync(editor, {:execute_command, "half_page_down"})
    cursor = buffer_cursor(editor)
    refute cursor == @source_position
    assert_stale_ask(editor, state, action.id)

    :ok = Buffer.move_to(editor.buffer, @source_position)
    action = request_code_actions(editor)
    other = Path.join(dir, "other.txt")
    File.write!(other, "unrelated source\n")

    state = send_gui_action_sync(editor, {:open_file, other})
    opened = active_window_buffer(editor)
    assert Buffer.file_path(opened) == other
    on_exit(fn -> Buffer.close_if_clean(opened) end)
    refute opened == editor.buffer
    assert_stale_ask(editor, state, action.id)
    assert active_ask(editor) == nil
    assert buffer_content(editor) == @recovery_source
    assert Buffer.content(opened) == "unrelated source\n"
  end

  @tag :tmp_dir
  test "empty references jump by key and pointer, but reject scroll and edit replays",
       %{tmp_dir: dir} do
    editor = start_recovery_editor(dir)
    WorkspaceLsp.attach_for_worker_replies(@sync_table, editor.buffer)

    for route <- [:keyboard, :pointer] do
      :ok = Buffer.move_to(editor.buffer, @source_position)
      action = request_references(editor)
      activate(editor, route, action, "<SPC>cd")

      {worker, ref, %{"textDocument" => %{"uri" => uri}, "position" => position}} =
        await_request(editor, "textDocument/definition")

      assert position == @lsp_position
      assert Ordered.waiting_for(editor_state(editor)) == {:navigation, ref}

      {line, col} = @definition_position
      target = %{"line" => line, "character" => col}
      location = %{"uri" => uri, "range" => %{"start" => target, "end" => target}}
      send(worker, {:lsp_response, ref, {:ok, [location]}})

      wait_until(editor, &Ordered.idle?/1, message: "definition did not finish")
      assert active_window_buffer(editor) == editor.buffer
      assert buffer_cursor(editor) == @definition_position
      assert buffer_content(editor) == @recovery_source
    end

    :ok = Buffer.move_to(editor.buffer, @source_position)
    inspect_notice(editor, request_references(editor))
    state = send_gui_action_sync(editor, {:execute_command, "half_page_down"})
    assert Data.notice_actions(state) == []
    cursor = buffer_cursor(editor)
    refute cursor == @source_position
    assert_inspected_reference_rejected(editor, cursor)

    :ok = Buffer.move_to(editor.buffer, @source_position)
    action = request_references(editor)
    state = edit_body_line(editor, 4)
    assert Data.notice_actions(state) == []
    assert NoticeWorkflow.message(state) == nil
    state = send_gui_action_sync(editor, {:execute_command, action.id})
    assert_no_navigation(editor, state, @source_position)

    inspect_notice(editor, request_references(editor))
    edit_body_line(editor, 5)
    assert_inspected_reference_rejected(editor, @source_position)
  end

  @tag :tmp_dir
  test "search recovery preserves the exact word or query and returns input to the buffer",
       %{tmp_dir: dir} do
    ProjectSearchStub.set_results(dir, [])
    editor = start_recovery_editor(dir, startup_directory: dir)
    assert SyncServer.clients_for_buffer(editor.buffer, @sync_table) == []

    for route <- [:keyboard, :pointer] do
      state = send_keys_sync(editor, "<SPC>cD")
      action = offered_action(state, "No references to normalize_path (no server)", "SPC s p")
      activate(editor, route, action, "<SPC>sp")
      assert_project_search(editor, "normalize_path")
      send_keys_sync(editor, "<Esc>")
    end

    cursor = buffer_cursor(editor)
    state = send_keys_sync(editor, "/#{@failed_query}")
    assert MinibufferData.from_state(state).visible
    assert FocusOwner.derive(state).surface == :search

    state = send_keys_sync(editor, "<CR>")
    assert_notice_returned_focus(state)
    assert notice_message(editor) == @failed_search
    assert buffer_cursor(editor) == cursor

    state = send_keys_sync(editor, "<Esc>")
    assert_notice_returned_focus(state)
    assert buffer_cursor(editor) == cursor
    send_keys_sync(editor, "j")
    assert elem(buffer_cursor(editor), 0) == elem(cursor, 0) + 1

    for route <- [:keyboard, :pointer] do
      action = failed_search_action(editor)
      activate(editor, route, action, "<SPC>sp")
      assert_project_search(editor, @failed_query)
      send_keys_sync(editor, "<Esc>")
    end

    inspect_notice(editor, failed_search_action(editor))
    picker = picker_state(editor)
    assert picker.empty.title == @failed_search

    assert {[%{label: "search the project", annotation: "SPC s p"}], 0} =
             Picker.visible_items(picker)

    send_keys_sync(editor, "<CR>")
    assert_project_search(editor, @failed_query)
  end

  defp start_recovery_editor(dir, project_opts \\ []) do
    path = Path.join(dir, "recovery.txt")
    File.write!(path, @recovery_source)
    options = start_supervised!({Options, name: nil})
    {:ok, _} = Options.set(options, :persist_known_projects, false)
    {:ok, _} = Options.set(options, :persist_recent_files, false)

    project =
      start_supervised!(
        {Minga.Project,
         [
           name: nil,
           subscribe: false,
           options_server: options,
           command_frecency: %{},
           file_find_module: Minga.Project.SlowFileFind
         ] ++ project_opts}
      )

    editor =
      start_editor(@recovery_source,
        file_path: path,
        project_root: dir,
        project_server: project,
        options_server: options
      )

    :ok = WorkspaceLsp.bind_editor(editor.editor, @sync, @sync_table)
    :ok = Buffer.move_to(editor.buffer, @source_position)
    editor
  end

  defp offered_action(state, message, key) do
    assert NoticeWorkflow.message(state) == message
    assert [%{key: ^key} = action] = Data.notice_actions(state)
    action
  end

  defp activate(editor, :keyboard, _action, chord), do: send_keys_sync(editor, chord)

  defp activate(editor, :pointer, action, _chord),
    do: send_gui_action_sync(editor, {:execute_command, action.id})

  defp inspect_notice(editor, action) do
    send_gui_action_sync(editor, {:execute_command, "notice_details:" <> action.id})
    assert %{title: "Notice and next steps"} = picker_state(editor)
  end

  defp request_code_actions(editor) do
    send_keys_sync(editor, "<SPC>ca")
    {worker, ref, %{"range" => range}} = await_request(editor, "textDocument/codeAction")
    assert range == %{"start" => @lsp_position, "end" => @lsp_position}
    send(worker, {:lsp_response, ref, {:ok, []}})

    await_offered_action(editor, "No code actions at 3:5", "SPC a ?")
  end

  defp request_references(editor) do
    send_keys_sync(editor, "<SPC>cD")
    {worker, ref, %{"position" => position}} = await_request(editor, "textDocument/references")
    assert position == @lsp_position
    send(worker, {:lsp_response, ref, {:ok, []}})

    await_offered_action(editor, "No references to normalize_path", "SPC c d")
  end

  defp await_request(editor, method) do
    uri = SyncServer.path_to_uri(Buffer.file_path(editor.buffer))

    assert_receive {:workspace_lsp_async_request, ^method,
                    %{"textDocument" => %{"uri" => ^uri}} = params, worker, ref}

    refute worker == editor.editor
    {worker, ref, params}
  end

  defp await_offered_action(editor, message, key) do
    state =
      wait_until(editor, &(NoticeWorkflow.message(&1) == message),
        message: "the editor did not publish #{message}"
      )

    offered_action(state, message, key)
  end

  defp active_ask(editor, buffer \\ nil) do
    editor_state(editor).shell_runtime.state
    |> ShellState.inline_asks()
    |> InlineAsk.active(buffer || editor.buffer)
  end

  defp assert_stale_ask(editor, state, id) do
    assert Data.notice_actions(state) == []
    refute NoticeWorkflow.message(state) == "No code actions at 3:5"
    active = active_window_buffer(editor)
    cursor = Buffer.cursor(active)
    state = send_gui_action_sync(editor, {:execute_command, id})
    assert_no_lsp_request(state, active)
    assert active_window_buffer(editor) == active
    assert Buffer.cursor(active) == cursor
    assert active_ask(editor, active) == nil
  end

  defp edit_body_line(editor, line) do
    before = Buffer.version(editor.buffer)
    :ok = Buffer.replace_lines(editor.buffer, line, line, "changed body")
    :ok = Buffer.move_to(editor.buffer, @source_position)
    {version, sequence} = Buffer.sync_revision(editor.buffer)
    assert version != before
    assert buffer_cursor(editor) == @source_position

    # A mailbox barrier from the test does not order the Buffer's change event.
    wait_until(
      editor,
      fn state ->
        window = SessionState.active_window_struct(state.workspace)
        Window.anchor_sequence(window) == sequence
      end,
      message: "the editor did not observe the external buffer edit"
    )
  end

  defp assert_inspected_reference_rejected(editor, cursor) do
    assert picker_open?(editor)
    state = send_keys_sync(editor, "<CR>")
    refute picker_open?(editor)
    assert_no_navigation(editor, state, cursor)
  end

  defp assert_no_navigation(editor, state, cursor) do
    assert_no_lsp_request(state, editor.buffer)
    assert active_window_buffer(editor) == editor.buffer
    assert buffer_cursor(editor) == cursor
  end

  defp assert_no_lsp_request(state, buffer) do
    # Navigation suspends ordered input; code actions leave a separate worker pending.
    refute Ordered.waiting?(state)
    assert LSPState.workspace_worker(state.lsp, :code_action, buffer) == nil
    refute_received {:workspace_lsp_async_request, _, _, _, _}
  end

  defp failed_search_action(editor) do
    state = send_keys_sync(editor, "/#{@failed_query}<CR>")
    offered_action(state, @failed_search, "SPC s p")
  end

  defp assert_notice_returned_focus(state) do
    refute MinibufferData.from_state(state).visible
    assert Minga.Editing.mode(state) == :normal
    assert FocusOwner.derive(state).surface == :editor
  end

  defp assert_project_search(editor, query) do
    assert %{title: "Search project", query: ^query} = picker_state(editor)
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
end
