defmodule MingaEditor.Integration.NoticeActionsTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Keymap.Active
  alias Minga.RenderModel.Window.ScrollAuthority
  alias Minga.Test.Call
  alias Minga.Test.HeadlessPort
  alias Minga.Test.ParserQueryFixture
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Frontend.Protocol.ScrollBatch
  alias MingaEditor.Editing
  alias MingaEditor.MacroRecorder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.TabBar
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.Window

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
    send_gui_action(editor, {:surface_action, 128, popup.offer_id, "link", 2})

    assert {[
              %{label: "Reject", annotation: "SPC a d"},
              %{label: "Keep", annotation: "SPC a y"}
            ], _} = MingaEditor.UI.Picker.visible_items(picker_state(editor))

    click_reject(editor)
    assert buffer_content(editor) == "hello world"
    assert NoticeWorkflow.message(editor_state(editor)) == "Rejected the blocking Minga change"
    assert :empty = Buffer.prepare_review(editor.buffer, :latest)
  end

  @tag :tmp_dir
  test "the blocked inspector names the file when a Reject commit receipt is lost", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, fail_at: :commit_receipt)
    end)

    open_blocked_picker(editor)
    send_gui_action_sync(editor, reject_picker_action(editor))

    finished =
      wait_until(editor, fn state ->
        state |> NoticeWorkflow.message() |> to_string() |> String.contains?("Could not confirm")
      end)

    assert NoticeWorkflow.message(finished) =~ path
    assert NoticeWorkflow.message(finished) =~ "Check the file before retrying"
    assert File.read!(path) == "hello world"
  end

  @tag :tmp_dir
  test "a held inspector Reject defers document paste and a reconnect without blocking the Editor",
       %{
         tmp_dir: dir
       } do
    clipboard = Minga.Test.ClipboardFixture.start!()
    Hammox.stub(Minga.Clipboard.Mock, :read, fn -> "native " end)
    {editor, path} = blocked_file_editor(dir, clipboard_server: clipboard)
    buffer = editor.buffer
    test = self()
    assert {:ok, false} = Buffer.set_option(buffer, :wrap, false)

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, controller: test)
    end)

    open_blocked_picker(editor)
    action = reject_picker_action(editor)
    renderer = editor_state(editor).render.renderer
    telemetry_id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        telemetry_id,
        [:minga, :render, :emit_prepare, :stop],
        fn _event, _measurements, metadata, {test, renderer} ->
          if self() == renderer and metadata.keyframe?, do: send(test, :reconnect_keyframe)
        end,
        {test, renderer}
      )

    on_exit(fn -> :telemetry.detach(telemetry_id) end)
    frames = HeadlessPort.frame_count(editor.port)
    send(editor.editor, {:minga_input, {:gui_action, action}})
    assert_receive {:local_save_before_commit, ^buffer, _temporary, ^path}

    try do
      send(editor.editor, {:minga_input, {:resize, 64, 24}})
      editor_view = Call.state(editor.editor)
      assert editor_view.frontend.terminal_viewport.cols == 64

      Call.replace_state(editor.editor, fn state ->
        correlation = state.render.render_correlation
        identity = RenderCorrelation.next_timer_identity(correlation)
        timer = Process.send_after(self(), {:debounced_render, identity}, 0)
        {:scheduled, correlation} = RenderCorrelation.schedule(correlation, identity, timer)
        %{state | render: RenderState.accept_correlation(state.render, correlation)}
      end)

      wait_until(
        editor,
        &(RenderCorrelation.scheduled_identity(&1.render.render_correlation) == nil)
      )

      window = Map.fetch!(editor_view.workspace.windows.map, editor_view.workspace.windows.active)
      sequence = Window.authoritative_scroll_seq(window)
      ack = Window.scroll_ack(window) + 1

      batch = %ScrollBatch{
        window_id: window.id,
        delta_rows: 3,
        seq: ack,
        authoritative_scroll_seq: sequence,
        content_epoch: Window.accepted_content_epoch(window),
        fold_generation: Window.fold_generation(window)
      }

      send(editor.editor, {:minga_input, {:scroll_batch, batch}})
      handled = Call.state(editor.editor)
      resynced = Map.fetch!(handled.workspace.windows.map, window.id)
      assert Window.scroll_ack(resynced) == ack

      # The Editor issues its next scroll token, which moves the editor half and not the packed integer by one.
      assert Window.authoritative_scroll_seq(resynced) ==
               ScrollAuthority.next_editor(sequence, sequence)

      assert resynced.viewport == window.viewport

      pan_seq = resynced.horizontal_pan_ack + 1
      send(editor.editor, {:minga_input, {:horizontal_pan, window.id, 5, pan_seq}})
      panned = Call.state(editor.editor).workspace.windows.map[window.id]
      assert panned.horizontal_pan_ack == pan_seq
      assert panned.viewport == resynced.viewport

      send(editor.editor, {:file_changed_on_disk, path})
      send(editor.editor, {:file_changed_on_disk, path <> ".unrelated"})
      assert {:error, :review_in_progress} = Call.call(editor.editor, :api_save)

      disk_message = "External change detected: #{Path.basename(path)}"
      refute Enum.any?(message_store_entries(editor), &(&1.text == disk_message))

      [{_request, {_, id, {:blocker_reject, ^buffer, ^path, _timer, _origin}}}] =
        :gen_server.reqids_to_list(editor_view.interaction.keep_requests)

      send(editor.editor, {:blocker_reject_deadline, id})
      timed_out = Call.state(editor.editor)
      assert NoticeWorkflow.message(timed_out) =~ "Could not confirm the Reject write for #{path}"
      send_keys_async(editor, "0")
      send(editor.editor, {:minga_input, {:paste_event, "pasted "}})

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
      )

      send_keys_async(editor, "0")

      send(editor.editor, {:minga_input, {:ready, 64, 24, 0, :new_connection}})
      # An in-place reset before the new connection gets its first frame
      # must not replace the mandatory new-connection recovery.
      send(editor.editor, {:minga_input, {:ready, 65, 24, 0, :in_place_reset}})
      assert Call.state(editor.editor).frontend.terminal_viewport.cols == 65
      assert HeadlessPort.frame_count(editor.port) == frames
      assert File.read!(path) == "hello there"
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)

    assert NoticeWorkflow.message(editor_state(editor)) ==
             "Rejected the blocking Minga change in #{path}."

    assert File.read!(path) == "hello world"
    assert buffer_content(editor) == "pasted native hello world"
    assert buffer_cursor(editor) == {0, 0}
    assert_receive :reconnect_keyframe

    messages = message_store_entries(editor)
    assert Enum.any?(messages, &(&1.text == "External change detected: #{Path.basename(path)}"))
    assert Enum.any?(messages, &(&1.text =~ "Could not confirm the Reject write for #{path}"))
  end

  for surface <- [:editor, :messages] do
    @tag :tmp_dir
    test "Reject settlement preserves newer feedback and the #{surface} owner", %{tmp_dir: dir} do
      assert_settlement_owner(dir, unquote(surface))
    end
  end

  defp assert_settlement_owner(dir, surface) do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    test = self()

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, controller: test)
    end)

    open_blocked_picker(editor)
    action = reject_picker_action(editor)
    send(editor.editor, {:minga_input, {:gui_action, action}})
    assert_receive {:local_save_before_commit, ^buffer, _temporary, ^path}

    try do
      send_keys_async(editor, if(surface == :messages, do: "q", else: "0"))
      feedback = send_gui_action_sync(editor, {:execute_command, "quickfix_next"})
      assert NoticeWorkflow.message(feedback) == "The quickfix list is empty"

      if surface == :messages do
        send_gui_action_sync(editor, {:execute_command, "view_messages"})
        assert %{title: "Messages", focused: true} = output_drawer(editor)
      end
    after
      send(buffer, :continue_local_save_commit)
    end

    settled = wait_until(editor, &is_nil(&1.interaction.keep_requests))
    assert NoticeWorkflow.message(settled) == "The quickfix list is empty"
    assert File.read!(path) == "hello world"

    if surface == :messages do
      assert %{title: "Messages", focused: true} = output_drawer(editor)
    else
      assert buffer_cursor(editor) == {0, 0}
    end

    assert Enum.any?(message_store_entries(editor), fn row ->
             row.text == "Rejected the blocking Minga change in #{path}."
           end)
  end

  @tag :tmp_dir
  test "a parser motion and its edit replay in order after Reject settles in an inactive tab", %{
    tmp_dir: dir
  } do
    parser =
      start_supervised!(Supervisor.child_spec({ParserQueryFixture, self()}, id: make_ref()))

    {editor, path} =
      blocked_file_editor(dir,
        parser_manager: parser,
        name: "blocked.ex",
        content: "(world) tail"
      )

    source_tab = editor_state(editor).shell_runtime.state.tab_bar.active_id
    buffer = editor.buffer
    other = Path.join(Path.dirname(path), "other.ex")
    File.write!(other, "unrelated")

    open_in_new_test_tab(editor, other)
    other_buffer = active_buffer(editor)
    other_tab = editor_state(editor).shell_runtime.state.tab_bar.active_id
    refute source_tab == other_tab
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    assert active_buffer(editor) == buffer
    send_keys_sync(editor, "u")

    test = self()

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, controller: test)
    end)

    open_blocked_picker(editor)
    action = reject_picker_action(editor)
    send(editor.editor, {:minga_input, {:gui_action, action}})
    assert_receive {:local_save_before_commit, ^buffer, _temporary, ^path}

    try do
      send_keys_async(editor, "0%x:bnext<CR>x")
      switched = send_gui_action_sync(editor, {:execute_command, "buffer_next"})
      assert switched.shell_runtime.state.tab_bar.active_id == other_tab
    after
      send(buffer, :continue_local_save_commit)
    end

    wait_until(editor, &is_nil(&1.interaction.keep_requests))
    refute_received {:parser_query, _, ^buffer, _, _, _}
    assert File.read!(path) == "(world) tail"

    feedback = send_gui_action_sync(editor, {:execute_command, "quickfix_next"})
    assert NoticeWorkflow.message(feedback) == "The quickfix list is empty"
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})

    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    assert buffer_content(editor) == "(world) tail"
    GenServer.reply(reply, {:ok, {0, 6}})
    await_input(editor)
    assert buffer_content(editor) == "(world tail"
    assert active_buffer(editor) == other_buffer
    assert Buffer.content(other_buffer) == "unrelated"
    assert NoticeWorkflow.message(editor_state(editor)) == "The quickfix list is empty"
  end

  @tag :tmp_dir
  test "global Save waits behind the held Reject and saves the preceding queued edit", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    test = self()

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, controller: test)
    end)

    open_blocked_picker(editor)
    action = reject_picker_action(editor)
    send(editor.editor, {:minga_input, {:gui_action, action}})
    assert_receive {:local_save_before_commit, ^buffer, _temporary, ^path}

    try do
      send(editor.editor, {:minga_input, {:key_press, ?0, 0}})
      send(editor.editor, {:minga_input, {:paste_event, "saved "}})
      send(editor.editor, {:minga_input, {:key_press, ?s, 0x02}})
      _responsive = Call.state(editor.editor)
      assert File.read!(path) == "hello there"
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:local_save_before_commit, ^buffer, _temporary, ^path}

    try do
      assert File.read!(path) == "hello world"
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(path) == "saved hello world"
  end

  @tag :tmp_dir
  test "native clipboard text reaches Eval without consulting the held document", %{tmp_dir: dir} do
    clipboard = Minga.Test.ClipboardFixture.start!()
    Hammox.stub(Minga.Clipboard.Mock, :read, fn -> "1 + 2" end)
    {editor, path} = blocked_file_editor(dir, clipboard_server: clipboard)
    hold_inspector_reject(editor, path)

    try do
      eval = send_gui_action_sync(editor, {:execute_command, "enter_eval"})
      assert eval.workspace.editing.mode == :eval

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
      )

      wait_until(editor, fn state ->
        match?(%{mode_state: %Minga.Mode.EvalState{input: "1 + 2"}}, state.workspace.editing)
      end)

      state = send_held_return(editor)
      assert NoticeWorkflow.message(state) == "3"
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    wait_until(editor, &is_nil(&1.interaction.keep_requests))
    assert buffer_content(editor) == "hello world"
  end

  @tag :tmp_dir
  test "a failed parser motion does not discard later physical input held by Reject", %{
    tmp_dir: dir
  } do
    {editor, path} = parser_blocked_file_editor(dir)
    buffer = editor.buffer
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0%x")
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(reply, {:error, :no_tree})
    await_input(editor)

    assert buffer_content(editor) == "world) (code) tail"
    assert File.read!(path) == "(world) (code) tail"
  end

  @tag :tmp_dir
  test "a held physical tail stays behind a macro's second parser wait", %{tmp_dir: dir} do
    {editor, path} = parser_blocked_file_editor(dir)
    buffer = editor.buffer
    steps = Enum.map(~c"%2l%l", &{&1, 0})

    Call.replace_state(editor.editor, fn state ->
      Editing.set_macro_recorder(
        state,
        MacroRecorder.put_macro(Editing.macro_recorder(state), "a", steps)
      )
    end)

    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0@ax")
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:parser_query, first, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(first, {:ok, {0, 6}})
    assert_receive {:parser_query, second, ^buffer, _, {:match_item, {0, 8}}, _}
    assert buffer_content(editor) == "(world) (code) tail"
    GenServer.reply(second, {:ok, {0, 13}})
    await_input(editor)

    assert buffer_content(editor) == "(world) (code)tail"
  end

  @tag :tmp_dir
  test "retiring a held document input epoch records its Reject receipt once", %{tmp_dir: dir} do
    {editor, path} = parser_blocked_file_editor(dir)
    buffer = editor.buffer
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0%x")
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    send_keys_async(editor, "<C-g>")
    await_input(editor)
    GenServer.reply(reply, {:ok, {0, 6}})

    assert buffer_content(editor) == "(world) (code) tail"
    assert File.read!(path) == "(world) (code) tail"

    receipt = "Rejected the blocking Minga change in #{path}."
    assert [%{text: ^receipt}] = Enum.filter(message_store_entries(editor), &(&1.text == receipt))
  end

  @tag :tmp_dir
  test "periodic session capture and native Quit await an inactive Reject without dropping its file",
       %{tmp_dir: dir} do
    {editor, path} = blocked_file_editor(dir, project_root: dir)
    other = Path.join(Path.dirname(path), "other.txt")
    File.write!(other, "other")
    :ok = MingaEditor.open_file(editor.editor, other)
    assert {:ok, 0} = Buffer.set_option(active_buffer(editor), :auto_save_delay_ms, 0)
    assert :ok = Buffer.insert_text(active_buffer(editor), "unsaved ")
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    assert active_buffer(editor) == editor.buffer
    send_keys_sync(editor, "u")

    store = [session_dir: Path.join(dir, "session"), project_root: dir]

    Call.replace_state(editor.editor, fn state ->
      %{state | session: MingaEditor.State.Session.new(store)}
    end)

    hold_inspector_reject(editor, path)

    try do
      send_gui_action_sync(editor, {:execute_command, "buffer_next"})
      assert active_buffer(editor) != editor.buffer
      send(editor.editor, :save_session)
      send(editor.editor, :save_session)
      send(editor.editor, {:minga_input, {:application_quit_request, 521}})

      state = Call.state(editor.editor)
      assert state.session.application_quit == {:requesting, 521}
      assert state.session.pending_quit == nil
      assert {:error, :enoent} = Minga.Session.load(store)
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    wait_until(
      editor,
      &match?(%{pending_quit: %{origin: {:application, 521}, unsaved: 1}}, &1.session)
    )

    wait_until_screen(editor, fn ->
      case Minga.Session.load(store) do
        {:ok, %{active_file: ^other, buffers: entries}} ->
          MapSet.new(entries, & &1.file) == MapSet.new([path, other])

        _missing ->
          false
      end
    end)

    assert File.read!(path) == "hello world"
  end

  for response <- [:edits, :request_failed] do
    @tag :tmp_dir
    test "an outstanding formatter's #{response} result cannot block the editor or save behind Reject",
         %{tmp_dir: dir} do
      assert_held_format_result(dir, unquote(response))
    end
  end

  defp assert_held_format_result(dir, response) do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    launch = make_ref()
    identity = Buffer.file_sync_revision(buffer)

    operation =
      MingaEditor.State.LSP.FormatOperation.new(
        client: self(),
        ref: launch,
        buffer: buffer,
        identity: identity,
        continuation: {:save_after_format, buffer, identity, :save},
        encoding: :utf8,
        spinner_timer: make_ref(),
        cancellable_timer: make_ref(),
        timeout_timer: make_ref(),
        admitted?: true
      )

    Call.replace_state(editor.editor, fn state ->
      %{state | lsp: MingaEditor.State.LSP.track_format(state.lsp, operation)}
    end)

    hold_inspector_reject(editor, path)

    try do
      edit = %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        },
        "newText" => "formatted"
      }

      reply = if response == :edits, do: {:ok, [edit]}, else: {:error, :request_failed}
      send(editor.editor, {:lsp_response, launch, reply})
      state = Call.state(editor.editor)
      assert MingaEditor.State.LSP.fetch_format(state.lsp, launch) == :error
      assert NoticeWorkflow.message(state) =~ "Save skipped"
      assert File.read!(path) == "hello there"
    after
      send(buffer, :continue_local_save_commit)
    end

    wait_until(editor, &is_nil(&1.interaction.keep_requests))
    assert File.read!(path) == "hello world"
    assert buffer_content(editor) == "hello world"
  end

  @tag :tmp_dir
  test "admitted native file actions cannot wait on a held Reject's Buffer", %{tmp_dir: dir} do
    {editor, path} = blocked_file_editor(dir)
    window_id = active_window_id(editor)
    port = Minga.Test.HeadlessPort
    %{text_presentation_id: presentation_id} = port.window(editor.port, window_id)
    renderer = editor_state(editor).render.renderer

    Call.replace_state(renderer, fn state ->
      rendered = state.resident_windows[window_id].render_cache.text_presentation

      presentations =
        MingaEditor.Renderer.TextPresentations.acknowledge(state.text_presentations, [rendered])

      %{state | text_presentations: presentations}
    end)

    send(
      editor.editor,
      {:minga_input, {:text_presentation_state, window_id, presentation_id, :active}}
    )

    hold_inspector_reject(editor, path)

    try do
      viewport = Call.state(editor.editor).workspace.windows.map[window_id].viewport

      for action <- [
            {:text_commit, {:document, window_id, presentation_id}, "not inserted"},
            {:scroll_to_visual_rank, window_id, presentation_id, 50},
            :cmd_copy,
            :cmd_cut
          ] do
        send(editor.editor, {:minga_input, {:gui_action, action}})
      end

      state = Call.state(editor.editor)
      assert state.workspace.windows.map[window_id].viewport == viewport
      assert NoticeWorkflow.message(state) =~ "Reject is writing this file"
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    wait_until(editor, &is_nil(&1.interaction.keep_requests))
    assert buffer_content(editor) == "hello world"
  end

  for following_input <- [:switch_buffer, :paste] do
    @tag :tmp_dir
    test "confirmed Save As keeps its original Buffer and precedes later #{following_input}", %{
      tmp_dir: dir
    } do
      assert_ordered_save_as(dir, unquote(following_input))
    end
  end

  defp assert_ordered_save_as(dir, following_input) do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    other = Path.join(Path.dirname(path), "other.txt")
    File.write!(other, "unrelated")
    :ok = MingaEditor.open_file(editor.editor, other)
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    send_keys_sync(editor, "u")

    Call.replace_state(editor.editor, fn state ->
      capabilities = %MingaEditor.Frontend.Capabilities{
        frontend_type: :native_gui,
        semantic_ui: true
      }

      put_in(state.frontend.capabilities, capabilities)
    end)

    dialog = send_gui_action_sync(editor, {:execute_command, "save_as_dialog"})
    assert {:save_as, request_id, ^buffer} = dialog.frontend.file_dialog
    hold_inspector_reject(editor, path)
    destination = Path.join(Path.dirname(path), "new.txt")

    try do
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:file_dialog_result, request_id, {:save_as, destination}}}}
      )

      case following_input do
        :switch_buffer ->
          switched = send_gui_action_sync(editor, {:execute_command, "buffer_next"})
          refute switched.workspace.buffers.active == buffer

        :paste ->
          send(editor.editor, {:minga_input, {:paste_event, "later paste "}})
      end

      assert Call.state(editor.editor).frontend.file_dialog == :idle
      refute File.exists?(destination)
    after
      send(buffer, :continue_local_save_commit)
    end

    try do
      assert_receive {:local_save_before_commit, ^buffer, _, ^destination}
    after
      send(buffer, :continue_local_save_commit)
    end

    assert Buffer.file_path(buffer) == destination
    assert File.read!(destination) == "hello world"
    assert File.read!(other) == "unrelated"
    await_input(editor)

    case following_input do
      :switch_buffer ->
        assert Buffer.file_path(active_buffer(editor)) == other

      :paste ->
        assert active_buffer(editor) == buffer and Buffer.content(buffer) =~ "later paste "
    end
  end

  @tag :tmp_dir
  test "native Quit inventories after a parser-suspended physical tail", %{tmp_dir: dir} do
    {editor, path} = parser_blocked_file_editor(dir)
    buffer = editor.buffer
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0%x")
      send(editor.editor, {:minga_input, {:application_quit_request, 522}})
      assert Call.state(editor.editor).session.application_quit == {:requesting, 522}
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    assert Call.state(editor.editor).session.application_quit == {:requesting, 522}
    GenServer.reply(reply, {:ok, {0, 6}})

    wait_until(
      editor,
      &match?(%{pending_quit: %{origin: {:application, 522}, unsaved: 1}}, &1.session)
    )

    assert buffer_content(editor) == "(world (code) tail"
    assert File.read!(path) == "(world) (code) tail"
  end

  @tag :tmp_dir
  test "native Quit cancels rather than discard a physical edit parked in another document", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    other = Path.join(Path.dirname(path), "other.txt")
    File.write!(other, "unrelated")
    :ok = MingaEditor.open_file(editor.editor, other)
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    send_keys_sync(editor, "u")
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0x")
      switched = send_gui_action_sync(editor, {:execute_command, "buffer_next"})
      refute switched.workspace.buffers.active == editor.buffer
      send(editor.editor, {:minga_input, {:application_quit_request, 523}})
      assert Call.state(editor.editor).session.application_quit == {:requesting, 523}
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    wait_until(editor, &(&1.session.application_quit == :idle))
    assert buffer_content(editor) == "hello world"
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    await_input(editor)
    assert buffer_content(editor) == "ello world"
    assert File.read!(path) == "hello world"
  end

  @tag :tmp_dir
  test "Select All cannot replace the meaning of an earlier document paste", %{tmp_dir: dir} do
    {editor, path} = blocked_file_editor(dir)
    hold_inspector_reject(editor, path)

    try do
      send(editor.editor, {:minga_input, {:paste_event, "pasted "}})
      send(editor.editor, {:minga_input, {:gui_action, {:execute_command, "select_all"}}})
      assert Call.state(editor.editor).workspace.editing.mode == :normal
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert editor_state(editor).workspace.editing.mode == :visual
    assert buffer_content(editor) =~ "hello"
    assert buffer_content(editor) =~ "world"
    assert buffer_content(editor) =~ "pasted "
    assert File.read!(path) == "hello world"
  end

  @tag :tmp_dir
  test "CUA Return enters the document tail without sampling the writing Buffer", %{tmp_dir: dir} do
    {editor, path} = blocked_file_editor(dir)
    hold_inspector_reject(editor, path)

    try do
      Call.replace_state(editor.editor, &put_in(&1.interaction.editing_model, :cua))
      assert send_held_return(editor).workspace.editing.mode == :normal
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert buffer_content(editor) == "hello \nworld"
  end

  @tag :tmp_dir
  test "a native paste captures clipboard text before Reject settles", %{tmp_dir: dir} do
    clipboard = Minga.Test.ClipboardFixture.start!()
    {:ok, source} = Agent.start_link(fn -> "original paste " end)
    owner = self()

    Hammox.stub(Minga.Clipboard.Mock, :read, fn ->
      text = Agent.get(source, & &1)
      send(owner, {:captured_clipboard, text})
      text
    end)

    {editor, path} = blocked_file_editor(dir, clipboard_server: clipboard)
    hold_inspector_reject(editor, path)

    try do
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
      )

      assert_receive {:captured_clipboard, "original paste "}
      Agent.update(source, fn _ -> "replacement paste " end)
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert buffer_content(editor) =~ "original paste "
    refute buffer_content(editor) =~ "replacement paste "
  end

  @tag :tmp_dir
  test "a marked composition survives a refused Reject at its still-current revision", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    window_id = active_window_id(editor)

    %{text_presentation_id: presentation_id} =
      Minga.Test.HeadlessPort.window(editor.port, window_id)

    Call.replace_state(editor_state(editor).render.renderer, fn state ->
      rendered = state.resident_windows[window_id].render_cache.text_presentation

      presentations =
        MingaEditor.Renderer.TextPresentations.acknowledge(state.text_presentations, [rendered])

      %{state | text_presentations: presentations}
    end)

    send(
      editor.editor,
      {:minga_input, {:text_presentation_state, window_id, presentation_id, :active}}
    )

    hold_inspector_reject(editor, path, fail_at: :rename)

    try do
      Call.replace_state(editor.editor, &put_in(&1.interaction.editing_model, :cua))

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:text_commit, {:document, window_id, presentation_id}, "日本"}}}
      )

      _state = Call.state(editor.editor)
      assert File.read!(path) == "hello there"
    after
      send(editor.buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert buffer_content(editor) =~ "日本"
    assert String.replace(buffer_content(editor), "日本", "") == "hello there"
    assert File.read!(path) == "hello there"
  end

  @tag :tmp_dir
  test "Save As confirmed during a released Reject's parser wait follows the earlier edit",
       %{tmp_dir: dir} do
    {editor, path} = parser_blocked_file_editor(dir)
    buffer = editor.buffer
    request_id = open_save_as_panel(editor, buffer)
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0%x")
    after
      send(buffer, :continue_local_save_commit)
    end

    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    destination = Path.join(Path.dirname(path), "copy.ex")

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:file_dialog_result, request_id, {:save_as, destination}}}}
    )

    assert Call.state(editor.editor).frontend.file_dialog == :idle
    refute File.exists?(destination)
    GenServer.reply(reply, {:ok, {0, 6}})

    try do
      assert_receive {:local_save_before_commit, ^buffer, _, ^destination}
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(destination) == "(world (code) tail"
    assert File.read!(path) == "(world) (code) tail"
  end

  @tag :tmp_dir
  test "Save As confirmed after settlement stays behind keys parked in the original tab", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    request = open_save_as_panel(editor, buffer)
    other = Path.join(Path.dirname(path), "other.txt")
    File.write!(other, "other")
    open_in_new_test_tab(editor, other)
    send_gui_action_sync(editor, {:execute_command, "buffer_prev"})
    assert active_buffer(editor) == buffer
    send_keys_sync(editor, "u")
    hold_inspector_reject(editor, path)

    try do
      send_keys_async(editor, "0x")
      switched = send_gui_action_sync(editor, {:execute_command, "buffer_next"})
      refute switched.workspace.buffers.active == buffer
    after
      send(buffer, :continue_local_save_commit)
    end

    wait_until(editor, &is_nil(&1.interaction.keep_requests))
    destination = Path.join(Path.dirname(path), "copy.txt")

    try do
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:file_dialog_result, request, {:save_as, destination}}}}
      )

      inactive = Call.state(editor.editor)
      refute inactive.workspace.buffers.active == buffer
      assert inactive.frontend.file_dialog == :idle
      assert buffer_content(editor) == "hello world"
      refute File.exists?(destination)

      send(editor.editor, {:minga_input, {:gui_action, {:execute_command, "buffer_prev"}}})
      assert_receive {:local_save_before_commit, ^buffer, _, ^destination}
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(destination) == "ello world"
    assert File.read!(other) == "other"
    assert Buffer.file_path(buffer) == destination
  end

  @tag :tmp_dir
  test "Save As confirmation cannot get ahead of an earlier clipboard read", %{tmp_dir: dir} do
    clipboard = Minga.Test.ClipboardFixture.start!()
    owner = self()

    Hammox.stub(Minga.Clipboard.Mock, :read, fn ->
      send(owner, {:reading_clipboard, self()})

      receive do
        :release_earlier_paste -> "earlier "
      end
    end)

    {editor, path} = blocked_file_editor(dir, clipboard_server: clipboard)
    buffer = editor.buffer
    request = open_save_as_panel(editor, buffer)
    hold_inspector_reject(editor, path)
    destination = Path.join(Path.dirname(path), "copy.txt")

    worker =
      try do
        send_keys_async(editor, "0")

        send(
          editor.editor,
          {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
        )

        assert_receive {:reading_clipboard, worker}

        send(
          editor.editor,
          {:minga_input, {:gui_action, {:file_dialog_result, request, {:save_as, destination}}}}
        )

        assert Call.state(editor.editor).frontend.file_dialog == :idle
        refute File.exists?(destination)
        worker
      after
        send(buffer, :continue_local_save_commit)
      end

    try do
      wait_until(editor, &is_nil(&1.interaction.keep_requests))
      refute File.exists?(destination)
    after
      send(worker, :release_earlier_paste)
    end

    try do
      assert_receive {:local_save_before_commit, ^buffer, _, ^destination}
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(destination) == "earlier hello world"
    assert File.read!(path) == "hello world"
  end

  @tag :tmp_dir
  test "Quickfix refuses a real-path jump to a symlink-open Buffer without waiting", %{
    tmp_dir: dir
  } do
    {editor, link} = blocked_file_editor(dir, symlink: true)
    buffer = editor.buffer
    real = Path.join(Path.dirname(link), "real.txt")
    assert {:ok, ^buffer} = Buffer.registered_file_buffer(real)
    assert :not_found = Buffer.pid_for_path(real)
    rows = [{{real, {0, 0}, :file}, "visited through backing name"}]
    list = MingaEditor.Quickfix.replace(:captured, "locations", rows, nil)
    Call.replace_state(editor.editor, &MingaEditor.State.put_quickfix(&1, list))
    hold_inspector_reject(editor, real)

    try do
      send(editor.editor, {:minga_input, {:gui_action, {:execute_command, "quickfix_next"}}})
      state = Call.state(editor.editor)
      assert NoticeWorkflow.message(state) == "The quickfix location is unavailable"
      assert File.read!(real) == "hello there"
      editor_pid = editor.editor
      {:messages, messages} = Process.info(buffer, :messages)
      refute Enum.any?(messages, &match?({:"$gen_call", {^editor_pid, _}, _}, &1))
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(real) == "hello world"
  end

  @tag :tmp_dir
  test "Quickfix visits an available file without sampling the outgoing Reject writer", %{
    tmp_dir: dir
  } do
    {editor, path} = blocked_file_editor(dir)
    buffer = editor.buffer
    other = Path.join(Path.dirname(path), "other.txt")
    File.write!(other, "unrelated")

    list =
      MingaEditor.Quickfix.replace(
        :captured,
        "locations",
        [{{other, {0, 5}, :file}, "other"}],
        nil
      )

    Call.replace_state(editor.editor, &MingaEditor.State.put_quickfix(&1, list))
    send_keys_sync(editor, "0lllu")
    assert Buffer.cursor(buffer) == {0, 3}
    hold_inspector_reject(editor, path)

    try do
      send(editor.editor, {:minga_input, {:gui_action, {:execute_command, "quickfix_next"}}})

      state = Call.state(editor.editor)
      visited = state.workspace.buffers.active
      refute visited == buffer
      assert Buffer.file_path(visited) == other
      assert Buffer.cursor(visited) == {0, 5}
      assert File.read!(path) == "hello there"
      editor_pid = editor.editor
      {:messages, messages} = Process.info(buffer, :messages)
      refute Enum.any?(messages, &match?({:"$gen_call", {^editor_pid, _}, _}, &1))
    after
      send(buffer, :continue_local_save_commit)
    end

    await_input(editor)
    assert File.read!(path) == "hello world"

    send_keys_sync(editor, "<C-o>")
    assert active_buffer(editor) == buffer
    assert Buffer.cursor(buffer) == {0, 3}
  end

  defp open_in_new_test_tab(editor, path) do
    Call.replace_state(editor.editor, fn state ->
      shell = state.shell_runtime.state
      {tabs, tab} = TabBar.insert(shell.tab_bar, :file, Path.basename(path))

      runtime =
        Runtime.install_traditional_state(
          state.shell_runtime,
          ShellState.install_tab_bar(shell, tabs)
        )

      MingaEditor.TabWorkflow.switch(%{state | shell_runtime: runtime}, tab.id)
    end)

    :ok = MingaEditor.open_file(editor.editor, path)
  end

  defp send_held_return(editor) do
    send(editor.editor, {:minga_input, {:key_press, 13, 0}})
    Call.state(editor.editor)
  catch
    :exit, {:timeout, _} -> flunk(inspect(Process.info(editor.editor, :current_stacktrace)))
  end

  defp open_save_as_panel(editor, buffer) do
    Call.replace_state(editor.editor, fn state ->
      caps = %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui, semantic_ui: true}
      put_in(state.frontend.capabilities, caps)
    end)

    dialog = send_gui_action_sync(editor, {:execute_command, "save_as_dialog"})
    assert {:save_as, request_id, ^buffer} = dialog.frontend.file_dialog
    request_id
  end

  defp parser_blocked_file_editor(dir) do
    parser =
      start_supervised!(Supervisor.child_spec({ParserQueryFixture, self()}, id: make_ref()))

    blocked_file_editor(dir,
      parser_manager: parser,
      name: "blocked.ex",
      content: "(world) (code) tail"
    )
  end

  defp hold_inspector_reject(editor, path, options \\ []) do
    buffer = editor.buffer
    test = self()

    Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, Keyword.put(options, :controller, test))
    end)

    open_blocked_picker(editor)
    send(editor.editor, {:minga_input, {:gui_action, reject_picker_action(editor)}})
    assert_receive {:local_save_before_commit, ^buffer, _tmp, ^path}
  end

  defp open_blocked_picker(editor) do
    [reject, _keep] = Data.notice_actions(editor_state(editor))
    popup = open_blocked_inspection(editor, reject.id)
    send_gui_action(editor, {:surface_action, 128, popup.offer_id, "link", 2})
  end

  defp blocked_file_editor(root, opts \\ []) do
    dir = Path.join(root, "run-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    path = Path.join(dir, Keyword.get(opts, :name, "blocked.txt"))

    if opts[:symlink] do
      real = Path.join(dir, "real.txt")
      File.write!(real, "")
      File.ln_s!(real, path)
    else
      File.write!(path, "")
    end

    keymap = start_supervised!({Active, name: nil})
    options = start_supervised!({Minga.Config.Options, name: nil})

    buffer =
      start_supervised!(
        {Buffer,
         file_path: path,
         swap_dir: Path.join(dir, "swap"),
         persistence_file_system: Minga.Buffer.ControllableFileSystem}
      )

    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    assert :ok = Buffer.insert_text(buffer, Keyword.get(opts, :content, "hello world"))
    assert :ok = Buffer.save(buffer)
    {text, version} = Buffer.content_with_version(buffer)
    identity = {:buffer, path}
    revision = FileMutation.revision(text, version, identity)

    assert {:ok, _} =
             Buffer.conditional_mutate(
               buffer,
               revision,
               {:edit, [{"world", "there"}]},
               identity,
               EditSource.minga("t", "s1")
             )

    editor =
      start_editor_with_buffer(
        buffer,
        [
          keymap_server: keymap,
          options_server: options,
          rendering: :enabled,
          width: 80,
          height: 24
        ] ++
          Keyword.take(opts, [
            :clipboard_server,
            :parser_manager,
            :parser_query_timeout,
            :project_root
          ])
      )

    blocked =
      Call.replace_state(editor.editor, &BlockedReviewWorkflow.move_history(&1, buffer, :undo))

    assert NoticeWorkflow.message(blocked) == "Undo blocked: Minga t/s1"
    {editor, path}
  end

  defp click_reject(editor), do: send_gui_action(editor, reject_picker_action(editor))

  defp reject_picker_action(editor) do
    {:picker, %{picker_ui: %{activation_offer: offer}}} =
      editor_state(editor).shell_runtime.state.modal

    {id, _, _} =
      Enum.find(MingaEditor.State.Picker.ActivationOffer.offered_items(offer), fn {_, _, item} ->
        item.label == "Reject"
      end)

    {:picker_item_activate, offer.generation, id}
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
    send_gui_action_sync(editor, {:surface_action, 128, popup.offer_id, "link", 2})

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
