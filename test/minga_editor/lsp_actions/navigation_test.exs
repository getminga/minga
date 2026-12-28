defmodule MingaEditor.LspActions.NavigationTest do
  @moduledoc "Tests definition-family request positions, response dispatch, and navigation."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Hammox, only: [stub: 3]

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.Commands
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Layout
  alias MingaEditor.LspActions
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.Session.State, as: SessionState

  @sync __MODULE__.Sync
  @sync_table __MODULE__.Clients
  @events __MODULE__.LspEvents

  setup_all do
    WorkspaceLsp.start_private!(__MODULE__, @sync, @sync_table)
  end

  @source "é😀source\n"
  @destination "header\n😀target\n"

  for {encoding, source_col, target_col} <- [{:utf8, 6, 4}, {:utf16, 3, 2}, {:utf32, 2, 1}],
      {command, method, shape} <- [
        {:goto_definition, "textDocument/definition", :location},
        {:goto_type_definition, "textDocument/typeDefinition", :link},
        {:goto_implementation, "textDocument/implementation", :link}
      ] do
    @tag :tmp_dir
    test "#{command} sends and lands on a position negotiated as #{encoding}", %{tmp_dir: dir} do
      {state, source, path, worker, ref} =
        admitted_navigation(
          dir,
          unquote(command),
          unquote(method),
          unquote(encoding),
          unquote(source_col)
        )

      assert state.workspace.buffers.active == source
      target = location(path, 1, unquote(target_col))

      response =
        case unquote(shape) do
          :location -> target
          :link -> [link(target)]
        end

      state = handle_navigation_reply(state, worker, ref, response)
      destination = state.workspace.buffers.active
      on_exit(fn -> Buffer.close_if_clean(destination) end)
      assert_target_buffer(destination, path)
    end
  end

  @tag :tmp_dir
  test "choosing an implementation in the picker opens the UTF-32 target", %{tmp_dir: dir} do
    {ctx, path, ref} =
      request(dir, :goto_implementation, "textDocument/implementation", :utf32, 2)

    other = location(Buffer.file_path(ctx.buffer), 0, 2)
    send(ctx.editor, {:lsp_response, ref, {:ok, [other, link(location(path, 1, 1))]}})

    assert picker_open?(ctx)
    assert active_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "dest<CR>")
    assert_target(ctx, path)
  end

  @tag :tmp_dir
  test "accepting Open in Peek Definition jumps to the UTF-16 target", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :peek_definition, "textDocument/definition", :utf16, 3)
    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "<CR>")
    assert_target(ctx, path)
    target = active_buffer(ctx)
    on_exit(fn -> Buffer.close_if_clean(target) end)

    assert_receive {:minga_event, :buffer_opened,
                    %Events.BufferEvent{path: ^path, buffer: ^target}}
  end

  @tag :tmp_dir
  test "Peek Definition marks the bare-CR target line before jumping to it", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :peek_definition, "textDocument/definition", :utf16, 3)
    File.write!(path, "a\r😀target\nwrong row\n")
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    popup = MingaEditor.Shell.Runtime.state(editor_state(ctx).shell_runtime).hover_popup
    assert MingaEditor.HoverPopup.copy_text(popup) =~ "▶    2 │ 😀target"
    assert active_buffer(ctx) == ctx.buffer

    send_keys_sync(ctx, "<CR>")
    target = active_buffer(ctx)
    assert Buffer.file_path(target) == path
    assert Buffer.cursor(target) == {0, 6}
  end

  @tag :tmp_dir
  test "Peek Open reports a changed destination without leaving the source", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :peek_definition, "textDocument/definition", :utf16, 3)
    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    File.write!(path, "header\ns\n")
    send_keys_sync(ctx, "<CR>")

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 6}
    assert minibuffer(ctx) == "Location target changed"
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "definition resolves a bare-CR destination line and its UTF-16 column", %{tmp_dir: dir} do
    {ctx, path, ref} = request(dir, :goto_definition, "textDocument/definition", :utf16, 3)
    File.write!(path, "a\r😀target\nwrong row\n")
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    target = active_buffer(ctx)
    assert Buffer.file_path(target) == path
    assert {0, 6} = Buffer.cursor(target)
    assert %{0 => <<"a\r😀", "target">>} = Buffer.lines_at(target, [0])
  end

  @tag :tmp_dir
  test "a rejected definition leaves an already-open destination unchanged", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    send_keys_sync(ctx, ":e #{path}<CR>")
    target = active_buffer(ctx)
    Buffer.replace_content(target, "header\ns\n")
    Buffer.move_to(target, {0, 1})
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    attach_client(ctx, {:ok, :utf16})
    ref = send_request(ctx, :goto_definition, "textDocument/definition", 3)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    assert minibuffer(ctx) == "Location target changed"
    assert Buffer.content(target) == "header\ns\n"
    assert Buffer.cursor(target) == {0, 1}
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "a canonical definition URI reuses the live text in an open symlink alias", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    alias_path = Path.join(Path.dirname(path), "alias.txt")
    File.ln_s!(path, alias_path)
    send_keys_sync(ctx, ":e #{alias_path}<CR>")
    target = active_buffer(ctx)
    assert Buffer.file_path(target) == alias_path
    :ok = Buffer.replace_content(target, "header\né😀target\n")
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    :ok = Events.subscribe(:buffer_opened, ctx.events_registry)
    attach_client(ctx, {:ok, :utf16})
    ref = send_request(ctx, :goto_definition, "textDocument/definition", 3)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 3)}})

    assert active_buffer(ctx) == target
    assert Buffer.content(target) == "header\né😀target\n"
    assert Buffer.cursor(target) == {1, 6}
    refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
  end

  @tag :tmp_dir
  test "the implementation picker reports a missing file without moving in the source", %{
    tmp_dir: dir
  } do
    {ctx, path, ref} =
      request(dir, :goto_implementation, "textDocument/implementation", :utf32, 2)

    other = location(Buffer.file_path(ctx.buffer), 0, 2)
    send(ctx.editor, {:lsp_response, ref, {:ok, [other, location(path, 1, 1)]}})
    assert picker_open?(ctx)
    File.rm!(path)
    send_keys_sync(ctx, "dest<CR>")

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 6}
    assert minibuffer(ctx) == "Could not open #{path}"
  end

  @tag :tmp_dir
  test "a definition requested during initialization does not send a default position", %{
    tmp_dir: dir
  } do
    {ctx, _path} = start_navigation(dir)
    attach_client(ctx, {:error, :client_not_ready})
    :ok = Minga.API.execute(:goto_definition, ctx.editor)

    assert minibuffer(ctx) == "Language server is not ready"
    refute_receive {:navigation_request, "textDocument/definition", _params, _caller, _ref}
  end

  @tag :tmp_dir
  test "definition navigation survives a stale client entry", %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir)
    {client, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^client, :normal}
    register_client(ctx, client)

    :ok = Minga.API.execute(:goto_definition, ctx.editor)
    assert minibuffer(ctx) == "Language server is unavailable"
    assert active_buffer(ctx) == ctx.buffer
  end

  for {command, method} <- [
        {:goto_definition, "textDocument/definition"},
        {:find_references, "textDocument/references"}
      ] do
    @tag :tmp_dir
    test "#{command} does not send positions captured before a same-version restore",
         %{tmp_dir: dir} do
      path = Path.join(dir, "before-restore.txt")
      File.write!(path, @source)

      buffer =
        start_supervised!({Buffer, file_path: path, content: @source, events_registry: nil})

      :ok = Buffer.move_to(buffer, {0, 6})
      {_, version, sequence} = Buffer.file_sync_revision(buffer)

      # The worker sends both the hypothetical request and its terminal reply to this mailbox.
      :ok = Metadata.publish(%{}, :utf16)
      true = SyncServer.put_clients(buffer, [self()], @sync_table)
      on_exit(fn -> SyncServer.remove_buffer(buffer, @sync_table) end)

      state =
        Ordered.admit(navigation_state(buffer), {:key_press, ?a, 0}, fn _, state ->
          :ok = WorkspaceLsp.restore_after_capture(buffer, {0, 6})
          apply(LspActions, unquote(command), [state])
        end)

      assert {:navigation, ref} = Ordered.waiting_for(state)
      assert_receive {:lsp_response, ^ref, {:error, :stale_document} = result}

      refute_received {:"$gen_cast",
                       {:request_document_async, _, ^buffer, _, unquote(method), _, _, _}}

      state = complete_navigation(state, ref, result)
      refute Ordered.waiting?(state)
      assert {_, ^version, current_sequence} = Buffer.file_sync_revision(buffer)
      assert current_sequence > sequence
      assert Buffer.cursor(buffer) == {0, 6}

      assert NoticeWorkflow.message(state) ==
               "Navigation request rejected because the document changed"

      if unquote(command) == :find_references do
        assert %{status: :stale} = OperationFeedback.selected(state.feedback.operation_feedback)
      else
        assert OperationFeedback.selected(state.feedback.operation_feedback) == nil
      end
    end
  end

  for {command, method} <- [
        {:goto_definition, "textDocument/definition"},
        {:peek_definition, "textDocument/definition"},
        {:find_references, "textDocument/references"},
        {:goto_type_definition, "textDocument/typeDefinition"},
        {:goto_implementation, "textDocument/implementation"}
      ] do
    @tag :tmp_dir
    test "#{command} ignores a held reply after a same-version restore", %{tmp_dir: dir} do
      {state, buffer, path, worker, ref} =
        admitted_navigation(dir, unquote(command), unquote(method), :utf16, 3)

      {source_path, version, sequence} = Buffer.file_sync_revision(buffer)

      edit_and_restore(buffer)
      assert {^source_path, ^version, current_sequence} = Buffer.file_sync_revision(buffer)
      assert current_sequence > sequence
      assert Buffer.content(buffer) == @source
      assert Buffer.cursor(buffer) == {0, 6}

      target = location(path, 1, 2)

      response =
        case unquote(command) do
          command when command in [:find_references, :goto_implementation] ->
            [target, location(source_path, 0, 0)]

          _command ->
            target
        end

      state = handle_navigation_reply(state, worker, ref, response)

      assert ShellState.modal(state.shell_runtime.state) == :none
      assert ShellState.hover_popup(state.shell_runtime.state) == nil
      assert state.workspace.buffers.active == buffer
      assert Buffer.cursor(buffer) == {0, 6}

      if unquote(command) == :find_references do
        assert %{status: :stale} = OperationFeedback.selected(state.feedback.operation_feedback)
      end
    end
  end

  defp edit_and_restore(buffer) do
    :ok = Buffer.insert_text(buffer, "x")
    :ok = Buffer.undo(buffer)
    :ok = Buffer.move_to(buffer, {0, 6})
  end

  defp stub_state do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %SessionState{}
    }
  end

  describe "handle_type_definition_response/3" do
    test "error sets status message" do
      {:failed, state} =
        LspActions.handle_type_definition_response(stub_state(), {:error, "timeout"}, :utf16)

      assert %{title: "Type definition request failed"} =
               MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
    end

    test "nil result sets status message" do
      {:failed, state} =
        LspActions.handle_type_definition_response(stub_state(), {:ok, nil}, :utf16)

      assert state.shell_runtime.state.notice.message == "No type definition found"
    end

    test "empty list sets status message" do
      {:failed, state} =
        LspActions.handle_type_definition_response(stub_state(), {:ok, []}, :utf16)

      assert state.shell_runtime.state.notice.message == "No type definition found"
    end
  end

  describe "handle_implementation_response/3" do
    test "error sets status message" do
      {:failed, state} =
        LspActions.handle_implementation_response(stub_state(), {:error, "timeout"}, :utf16)

      assert %{title: "Implementation request failed"} =
               MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
    end

    test "nil result sets status message" do
      {:failed, state} =
        LspActions.handle_implementation_response(stub_state(), {:ok, nil}, :utf16)

      assert state.shell_runtime.state.notice.message == "No implementation found"
    end

    test "empty list sets status message" do
      {:failed, state} =
        LspActions.handle_implementation_response(stub_state(), {:ok, []}, :utf16)

      assert state.shell_runtime.state.notice.message == "No implementation found"
    end
  end

  for leave <- [:other_pane, :return_to_origin] do
    @tag :tmp_dir
    test "a backend navigation reply is stale after #{leave} in a split showing the same buffer",
         %{tmp_dir: dir} do
      {ctx, path} = start_navigation(dir)
      assert :ok = Minga.API.execute(:split_vertical, ctx.editor)
      source = active_window_id(ctx)
      [other] = Map.keys(Layout.get(editor_state(ctx)).window_layouts) -- [source]
      :ok = Buffer.move_to(ctx.buffer, {0, 6})

      attach_client(ctx, {:ok, :utf16})
      ref = send_backend_request(ctx, &LspActions.goto_definition/1, "textDocument/definition", 3)
      focus_pane(ctx, other)
      assert active_window_id(ctx) == other

      if unquote(leave) == :return_to_origin do
        focus_pane(ctx, source)
        assert active_window_id(ctx) == source
      end

      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
      assert active_buffer(ctx) == ctx.buffer
      assert buffer_cursor(ctx) == {0, 6}
    end
  end

  @tag :tmp_dir
  test "a backend reply cannot navigate after one macro visits another pane and returns",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    assert :ok = Minga.API.execute(:split_vertical, ctx.editor)
    panes = Layout.get(editor_state(ctx)).window_layouts
    [{left, _}, {right, _}] = Enum.sort_by(panes, fn {_, %{content: {_, col, _, _}}} -> col end)
    focus_pane(ctx, left)
    send_keys_sync(ctx, "qa<Space>wl")
    assert active_window_id(ctx) == right
    send_keys_sync(ctx, "<Space>whq")
    assert active_window_id(ctx) == left
    :ok = Buffer.move_to(ctx.buffer, {0, 6})

    attach_client(ctx, {:ok, :utf16})
    ref = send_backend_request(ctx, &LspActions.goto_definition/1, "textDocument/definition", 3)
    send_keys_sync(ctx, "@a")
    assert active_window_id(ctx) == left
    assert buffer_cursor(ctx) == {0, 6}

    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 6}
  end

  @tag :tmp_dir
  test "a pane measurement applies immediately during navigation; the stale generation does not",
       %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir)
    window = focused_pane(ctx)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")
    send_keys_sync(ctx, "A!<Esc>")

    send_gui_action_sync(ctx, {:pane_row_fit, window.id, window.accessibility_generation + 1, 3})
    refute focused_pane(ctx).viewport.rows == 3
    send_gui_action_sync(ctx, {:pane_row_fit, window.id, window.accessibility_generation, 4})
    assert focused_pane(ctx).viewport.rows == 4
    assert buffer_content(ctx) == @source

    reply_at_source(ctx, ref)
    assert active_content(ctx) == "é😀source!\n"
  end

  @tag :tmp_dir
  test "native Undo keeps its source even when later keyboard keys follow a successful jump",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    assert :ok = MingaEditor.open_file(ctx.editor, path)
    destination = active_buffer(ctx)
    :ok = Buffer.insert_text(destination, "D")
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")
    send_gui_action_sync(ctx, {:execute_command, "undo"})
    send_keys_sync(ctx, "A!<Esc>")

    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
    assert active_buffer(ctx) == destination
    assert active_content(ctx) == "Dheader\n😀target!\n"
    assert buffer_content(ctx) == @source
  end

  @tag :tmp_dir
  test "physical keys run once at the destination of an earlier ordered jump", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")

    send_keys_sync(ctx, "A!<Esc>")
    assert buffer_content(ctx) == @source
    assert active_buffer(ctx) == ctx.buffer

    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
    assert active_content(ctx) == "header\n😀target!\n"
    assert buffer_content(ctx) == @source
  end

  @tag :tmp_dir
  test "an extension update cannot retire already accepted navigation and typing", %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")
    send_keys_sync(ctx, "A!<Esc>")

    update = %{
      name: :example_extension,
      source_type: :hex,
      old_ref: "1.0.0",
      new_ref: "1.1.0",
      commit_count: 0,
      branch: nil,
      pinned: false
    }

    send(
      ctx.editor,
      {:minga_event, :extension_updates_available,
       %Minga.Extension.UpdatesAvailableEvent{updates: [update]}}
    )

    assert editor_mode(ctx) == :normal
    assert Ordered.waiting_for(editor_state(ctx)) == {:navigation, ref}
    assert buffer_content(ctx) == @source

    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_content(ctx) == "header\n😀target!\n"
    assert buffer_content(ctx) == @source
    assert editor_mode(ctx) == :extension_confirm
  end

  for finish <- [:timeout, :interrupt] do
    @tag :tmp_dir
    test "#{finish} releases input and late navigation cannot revive the wait", %{tmp_dir: dir} do
      {ctx, path} = start_navigation(dir)
      attach_client(ctx, {:ok, :utf16})
      ref = start_input_navigation(ctx, "gd", "textDocument/definition")

      send_keys_sync(ctx, "A1<Esc>")
      assert buffer_content(ctx) == @source

      case unquote(finish) do
        :timeout -> send(ctx.editor, {:ordered_input_timeout, {:navigation, ref}})
        :interrupt -> send_keys_sync(ctx, "<C-g>")
      end

      send_keys_sync(ctx, "A2<Esc>")
      send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

      assert active_buffer(ctx) == ctx.buffer
      expected = if unquote(finish) == :timeout, do: "é😀source12\n", else: "é😀source2\n"
      assert buffer_content(ctx) == expected
    end
  end

  @tag :tmp_dir
  test "a backend switch away and back retires old input instead of replaying it in either buffer",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir, clipboard_server: held_clipboard())
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")
    click(ctx, active_window_id(ctx), 0, 0)
    send_keys_sync(ctx, "A1<Esc>")
    payload_paste(ctx, "PAYLOAD")
    native_paste(ctx)
    assert buffer_cursor(ctx) == {0, 6}

    assert :ok = MingaEditor.open_file(ctx.editor, path)
    assert active_content(ctx) == @destination
    assert :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    send_keys_sync(ctx, "A2<Esc>")
    assert buffer_content(ctx) == "é😀source2\n"
    refute_received {:clipboard_read, _}
  end

  @tag :tmp_dir
  test "closing the pane invalidates queued input even when the surviving pane shows the same buffer",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir, clipboard_server: held_clipboard())
    assert :ok = Minga.API.execute(:split_vertical, ctx.editor)
    closed = active_window_id(ctx)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")

    click(ctx, closed, 0, 0)
    payload_paste(ctx, "PAYLOAD")
    native_paste(ctx)
    send_keys_sync(ctx, "A1<Esc>")
    assert buffer_content(ctx) == @source

    assert :ok = Minga.API.execute(:window_close, ctx.editor)
    assert active_window_id(ctx) != closed
    assert active_buffer(ctx) == ctx.buffer
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == @source
    refute_received {:clipboard_read, _}
  end

  @tag :tmp_dir
  test "an ordered split click may focus its original pane without retargeting queued paste",
       %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir, clipboard_server: held_clipboard())
    assert :ok = Minga.API.execute(:split_vertical, ctx.editor)

    source = active_window_id(ctx)
    [target] = Map.keys(Layout.get(editor_state(ctx)).window_layouts) -- [source]
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")

    click(ctx, target, 0, 0)
    payload_paste(ctx, "PAYLOAD")
    native_paste(ctx)
    send_keys_sync(ctx, "i!<Esc>")
    assert active_window_id(ctx) == source
    assert buffer_content(ctx) == @source
    refute_received {:clipboard_read, _}

    send(ctx.editor, {:lsp_response, ref, {:ok, nil}})
    assert active_window_id(ctx) == target
    assert buffer_content(ctx) == "!é😀source\n"
    refute_received {:clipboard_read, _}
  end

  @tag :tmp_dir
  test "a cell in an ordered closed split is not replayed in the pane exposed underneath",
       %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir, clipboard_server: held_clipboard())
    assert :ok = Minga.API.execute(:split_vertical, ctx.editor)
    closed = active_window_id(ctx)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")

    send_gui_action_sync(ctx, {:execute_command, "window_close"})
    click(ctx, closed, 0, 0)
    payload_paste(ctx, "PAYLOAD")
    native_paste(ctx)
    send_keys_sync(ctx, "A!<Esc>")
    assert active_window_id(ctx) == closed

    send(ctx.editor, {:lsp_response, ref, {:ok, nil}})
    assert active_window_id(ctx) != closed
    assert buffer_cursor(ctx) == {0, 6}
    assert buffer_content(ctx) == @source
    refute_received {:clipboard_read, _}
  end

  @tag :tmp_dir
  test "a click and both forms of paste settle once in order after a same-pane jump", %{
    tmp_dir: dir
  } do
    {ctx, _path} = start_navigation(dir, clipboard_server: held_clipboard())
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gd", "textDocument/definition")

    click(ctx, active_window_id(ctx), 0, 0)
    send_keys_sync(ctx, "iA")
    payload_paste(ctx, "P")
    native_paste(ctx)
    send_keys_sync(ctx, "B<Esc>")
    assert buffer_cursor(ctx) == {0, 6}
    assert buffer_content(ctx) == @source
    refute_received {:clipboard_read, _}

    source = Buffer.file_path(ctx.buffer)
    send(ctx.editor, {:lsp_response, ref, {:ok, location(source, 0, 4)}})
    assert_receive {:clipboard_read, worker}
    assert buffer_content(ctx) == "APé😀source\n"

    :ok = Events.subscribe(:buffer_changed, ctx.events_registry)
    send(worker, {:clipboard_reply, "N"})
    buffer = ctx.buffer
    assert_receive {:minga_event, :buffer_changed, %Events.BufferChangedEvent{buffer: ^buffer}}
    assert active_content(ctx) == "APNBé😀source\n"
  end

  @tag :tmp_dir
  test "a held clipboard read precedes navigation, which still gates the rest of the same stream",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir, clipboard_server: held_clipboard())
    attach_client(ctx, {:ok, :utf16})
    send_keys_sync(ctx, "0i")
    native_paste(ctx)
    assert_receive {:clipboard_read, worker}

    send_keys_sync(ctx, "<Esc>gdA!<Esc>")
    refute_received {:navigation_request, "textDocument/definition", _, _, _}
    assert buffer_content(ctx) == @source
    send(worker, {:clipboard_reply, "N"})

    assert_receive {:navigation_request, "textDocument/definition", _, _, ref}
    assert buffer_content(ctx) == "Né😀source\n"
    assert active_buffer(ctx) == ctx.buffer
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
    assert active_content(ctx) == "header\n😀target!\n"
  end

  for picker <- [:selected, :invalid_target, :empty] do
    @tag :tmp_dir
    test "physical input follows the projected picker scope across nested macro expansion: #{picker}",
         %{tmp_dir: dir} do
      {ctx, path} = start_navigation(dir)
      # Record before attaching the server: invoking the keys captures the
      # navigation command without opening a picker during recording.
      send_keys_sync(ctx, "qagiqqb@aq")
      attach_client(ctx, {:ok, :utf16})
      ref = start_input_navigation(ctx, "@b", "textDocument/implementation")

      send_keys_sync(ctx, "dest<CR>A!<Esc>")
      assert buffer_content(ctx) == @source

      locations = picker_locations(ctx, path, unquote(picker))
      send(ctx.editor, {:lsp_response, ref, {:ok, locations}})
      refute picker_open?(ctx)

      if unquote(picker) == :selected do
        assert active_content(ctx) == "header\n😀target!\n"
      else
        assert active_buffer(ctx) == ctx.buffer

        if unquote(picker) == :invalid_target do
          assert minibuffer(ctx) == "Location target changed"
        end
      end

      assert buffer_content(ctx) == @source
    end
  end

  @tag :tmp_dir
  test "an inner macro's remaining key filters the opened picker before physical Enter",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    hit = Path.join(Path.dirname(path), "hit.txt")
    File.rename!(path, hit)

    send_keys_sync(ctx, "qagihqqb@aq")
    :ok = Buffer.move_to(ctx.buffer, {0, 6})
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "@b", "textDocument/implementation")
    send_keys_sync(ctx, "<CR>A!<Esc>")

    locations = [location(Buffer.file_path(ctx.buffer), 0, 3), location(hit, 1, 2)]
    send(ctx.editor, {:lsp_response, ref, {:ok, locations}})

    assert active_content(ctx) == "header\n😀target!\n"
    assert buffer_content(ctx) == @source
  end

  @tag :tmp_dir
  test "nested macro continuations and dot repeat precede later physical keys", %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir)
    send_keys_sync(ctx, "qagdA1<Esc>gdA2<Esc>qqb@aA3<Esc>q")
    :ok = Buffer.replace_content(ctx.buffer, @source)
    :ok = Buffer.move_to(ctx.buffer, {0, 6})

    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "@b", "textDocument/definition")
    send_keys_sync(ctx, ".A4<Esc>")
    assert buffer_content(ctx) == @source

    reply_at_source(ctx, ref)
    assert_receive {:navigation_request, "textDocument/definition", _, _, next_ref}
    assert active_content(ctx) == "é😀source1\n"

    reply_at_source(ctx, next_ref)
    # The replay finishes before dot repeats the outer insert and the physical
    # key appends the final 4. Both inner waits have exactly one continuation.
    assert active_content(ctx) == "é😀source12334\n"
  end

  @tag :tmp_dir
  test "a native text commit cannot send its remaining Vim keys ahead of navigation", %{
    tmp_dir: dir
  } do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, :utf16})

    send_gui_action_sync(ctx, {:text_commit, :ordered, "gdA!"})
    assert_receive {:navigation_request, "textDocument/definition", _, _, ref}
    send_keys_sync(ctx, "?<Esc>")
    assert buffer_content(ctx) == @source

    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 2)}})
    assert active_content(ctx) == "header\n😀target!?\n"
  end

  @tag :tmp_dir
  test "a dot change suspended inside Insert resumes before later physical keys", %{tmp_dir: dir} do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.Active.bind(keymap, :insert, "C-t", :goto_definition, "Go to definition")
    {ctx, _path} = start_navigation(dir, keymap_server: keymap)
    send_keys_sync(ctx, "A1<C-t>2<Esc>")
    assert buffer_content(ctx) == "é😀source12\n"
    :ok = Buffer.replace_content(ctx.buffer, @source)

    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, ".", "textDocument/definition")
    send_keys_sync(ctx, "A3<Esc>")
    assert buffer_content(ctx) == "é😀source1\n"

    reply_at_source(ctx, ref, 10)
    assert active_content(ctx) == "é😀source123\n"
  end

  @tag :tmp_dir
  test "invalid navigation aborts just the dependent macro rather than editing the source",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    send_keys_sync(ctx, "qagdA1<Esc>q")
    :ok = Buffer.replace_content(ctx.buffer, @source)
    :ok = Buffer.move_to(ctx.buffer, {0, 6})

    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "@a", "textDocument/definition")
    send_keys_sync(ctx, "A2<Esc>")
    send(ctx.editor, {:lsp_response, ref, {:ok, location(path, 1, 99)}})

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == "é😀source2\n"
  end

  @tag :tmp_dir
  test "an undecodable list of references retires input meant for the missing picker",
       %{tmp_dir: dir} do
    {ctx, _path} = start_navigation(dir)
    attach_client(ctx, {:ok, :utf16})
    ref = start_input_navigation(ctx, "gr", "textDocument/references")
    send_keys_sync(ctx, "A!<Esc>")
    send(ctx.editor, {:lsp_response, ref, {:ok, [%{}, %{}]}})

    assert minibuffer(ctx) =~ "No references to "
    refute picker_open?(ctx)
    assert buffer_content(ctx) == @source
    send_keys_sync(ctx, "A?<Esc>")
    assert buffer_content(ctx) == "é😀source?\n"
  end

  @tag :tmp_dir
  test "a failed picker selection retires the remaining keys of the same native commit",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, :utf16})
    send_gui_action_sync(ctx, {:text_commit, :ordered, "gidest\rx"})
    assert_receive {:navigation_request, "textDocument/implementation", _, _, ref}

    locations = picker_locations(ctx, path, :invalid_target)
    send(ctx.editor, {:lsp_response, ref, {:ok, locations}})

    refute picker_open?(ctx)
    assert minibuffer(ctx) == "Location target changed"
    assert active_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == @source
  end

  @tag :tmp_dir
  test "text commit waits for a macro's second navigation, ignoring old replies and deadlines",
       %{tmp_dir: dir} do
    {ctx, path} = start_navigation(dir)
    send_keys_sync(ctx, "qagdgdqqb@aq")
    attach_client(ctx, {:ok, :utf16})
    send_gui_action_sync(ctx, {:text_commit, :ordered, "@bx"})
    assert_receive {:navigation_request, "textDocument/definition", _, _, first}
    send_keys_sync(ctx, "A!<Esc>")

    reply_at_source(ctx, first)
    assert_receive {:navigation_request, "textDocument/definition", _, _, second}
    send(ctx.editor, {:ordered_input_timeout, {:navigation, first}})
    send(ctx.editor, {:lsp_response, first, {:ok, location(path, 1, 2)}})

    assert active_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == @source

    reply_at_source(ctx, second)
    assert active_content(ctx) == "😀source!\n"
  end

  test "if a reply starts a successor wait, the suspended continuation stays behind it" do
    buffer = start_supervised!({Buffer, content: ""})
    state = TestHelpers.base_state(buffer: buffer, rendering: :disabled, port_manager: nil)
    first = {:navigation, make_ref()}
    second = {:navigation, make_ref()}
    abandon = fn state, _reason -> state end

    dispatch = fn
      {:key_press, ?a, 0}, state ->
        state
        |> Ordered.await(first, 5_000, abandon)
        |> Ordered.continue_replay(fn state, inner ->
          state = inner.(state)
          :ok = Buffer.insert_text(buffer, "continuation ")
          state
        end)

      {:key_press, ?b, 0}, state ->
        :ok = Buffer.insert_text(buffer, "physical")
        state
    end

    state = Ordered.admit(state, {:key_press, ?a, 0}, dispatch)
    state = Ordered.admit(state, {:key_press, ?b, 0}, dispatch)

    assert {:handled, state} =
             Ordered.complete(state, first, fn state ->
               :ok = Buffer.insert_text(buffer, "first ")
               {:resume, Ordered.await(state, second, 5_000, abandon)}
             end)

    state = Ordered.drain(state, dispatch)
    assert Buffer.content(buffer) == "first "

    assert :unrelated =
             Ordered.complete(state, first, fn _state -> flunk("late reply applied") end)

    state = Ordered.expire(state, first)

    assert {:handled, state} =
             Ordered.complete(state, second, fn state ->
               :ok = Buffer.insert_text(buffer, "second ")
               {:resume, state}
             end)

    Ordered.drain(state, dispatch)
    assert Buffer.content(buffer) == "first second continuation physical"
  end

  for {command, method} <- [
        {:goto_definition, "textDocument/definition"},
        {:find_references, "textDocument/references"},
        {:goto_type_definition, "textDocument/typeDefinition"},
        {:goto_implementation, "textDocument/implementation"}
      ] do
    @tag :tmp_dir
    test "#{command} sends bare CR external line positions", %{tmp_dir: dir} do
      {state, buffer, uri} = request_admission_state(dir, "a\rb\r\ncat\n")
      :ok = Buffer.move_to(buffer, {1, 1})
      apply(LspActions, unquote(command), [state])

      assert_receive {:workspace_lsp_request, unquote(method),
                      %{
                        "textDocument" => %{"uri" => ^uri},
                        "position" => %{"line" => 2, "character" => 1}
                      }, _ref}
    end

    @tag :tmp_dir
    test "#{command} clamps interior CRLF under UTF-8", %{tmp_dir: dir} do
      {state, buffer, uri} = request_admission_state(dir, "é😀\nnext\n")
      :ok = Buffer.move_to(buffer, {0, 6})
      :ok = Buffer.insert_text(buffer, "\r")
      assert Buffer.cursor(buffer) == {0, 7}
      apply(LspActions, unquote(command), [state])

      assert_receive {:workspace_lsp_request, unquote(method),
                      %{
                        "textDocument" => %{"uri" => ^uri},
                        "position" => %{"line" => 0, "character" => 6}
                      }, _ref}
    end
  end

  defp request_admission_state(dir, source) do
    path = Path.join(dir, "origin.txt")
    File.write!(path, source)
    buffer = start_supervised!({Buffer, file_path: path, content: source})
    :ok = WorkspaceLsp.attach(@sync_table, buffer, :utf8)

    state = stub_state()
    workspace = %{state.workspace | buffers: %Buffers{active: buffer, list: [buffer]}}
    lsp = LSPState.new(sync_server: @sync, sync_table: @sync_table)
    {%{state | workspace: workspace, lsp: lsp}, buffer, SyncServer.path_to_uri(path)}
  end

  defp admitted_navigation(dir, command, method, encoding, source_col) do
    {origin, path} = navigation_files(dir)

    buffer =
      start_supervised!({Buffer, file_path: origin, content: @source, events_registry: @events})

    :ok = Buffer.move_to(buffer, {0, 6})
    attach_client(%{buffer: buffer}, {:ok, encoding})

    state =
      Ordered.admit(
        navigation_state(buffer),
        {:gui_action, {:execute_command, Atom.to_string(command)}},
        fn _, state -> Commands.execute(state, command) end
      )

    uri = SyncServer.path_to_uri(origin)

    assert_receive {:navigation_request, ^method,
                    %{
                      "textDocument" => %{"uri" => ^uri},
                      "position" => %{"line" => 0, "character" => ^source_col}
                    }, worker, ref}

    assert {:navigation, ^ref} = Ordered.waiting_for(state)

    assert_receive {:lsp_document_admitted, ^ref, %DocumentContext{encoding: ^encoding}} =
                     admission

    {state, _effects} = LspEventHandler.handle(state, admission)
    {state, buffer, path, worker, ref}
  end

  defp navigation_state(buffer) do
    state =
      TestHelpers.base_state(
        buffer: buffer,
        rendering: :disabled,
        parser_manager: nil,
        port_manager: nil
      )

    surfaces = ExtensionSurfaces.install_events_registry(state.extension_surfaces, @events)
    lsp = LSPState.new(sync_server: @sync, sync_table: @sync_table)
    %{state | lsp: lsp, extension_surfaces: surfaces}
  end

  defp handle_navigation_reply(state, worker, ref, response) do
    send(worker, {:lsp_response, ref, {:ok, response}})
    assert_receive {:lsp_response, ^ref, {:ok, ^response} = result}
    complete_navigation(state, ref, result)
  end

  defp complete_navigation(state, ref, result) do
    assert {:handled, state} =
             Ordered.complete(state, {:navigation, ref}, fn state ->
               LspEventHandler.complete_navigation(state, ref, result)
             end)

    state
  end

  defp focused_pane(ctx) do
    state = editor_state(ctx)
    Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)
  end

  defp focus_pane(ctx, id) do
    window = Map.fetch!(editor_state(ctx).workspace.windows.map, id)
    send_gui_action_sync(ctx, {:focus_window, id, window.accessibility_generation})
  end

  defp reply_at_source(ctx, ref, column \\ 0) do
    source = location(Buffer.file_path(ctx.buffer), 0, column)
    send(ctx.editor, {:lsp_response, ref, {:ok, source}})
  end

  defp picker_locations(_ctx, _path, :empty), do: [%{}, %{}]

  defp picker_locations(ctx, path, kind) do
    column = if kind == :invalid_target, do: 99, else: 2
    [location(Buffer.file_path(ctx.buffer), 0, 3), location(path, 1, column)]
  end

  defp start_input_navigation(ctx, keys, method) do
    send_keys_sync(ctx, keys)
    assert_receive {:navigation_request, ^method, _, _, ref}
    ref
  end

  defp payload_paste(ctx, text), do: send(ctx.editor, {:minga_input, {:paste_event, text}})

  defp native_paste(ctx),
    do:
      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
      )

  defp click(ctx, window, line, column) do
    %{content: {row, col, _, _}} =
      Map.fetch!(Layout.get(editor_state(ctx)).window_layouts, window)

    gutter = HitTest.buffer_gutter_width(ctx.buffer, Buffer.line_count(ctx.buffer))

    for type <- [:press, :release] do
      send(
        ctx.editor,
        {:minga_input, {:mouse_event, row + line, col + gutter + column, :left, 0, type, 1}}
      )
    end
  end

  defp held_clipboard do
    clipboard = Minga.Test.ClipboardFixture.start!()
    parent = self()
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    stub(Minga.Clipboard.Mock, :read, fn ->
      send(parent, {:clipboard_read, self()})

      receive do
        {:clipboard_reply, text} -> text
      after
        timeout -> raise "clipboard test did not release its read"
      end
    end)

    clipboard
  end

  defp request(dir, command, method, encoding, source_col) do
    {ctx, path} = start_navigation(dir)
    attach_client(ctx, {:ok, encoding})
    {ctx, path, send_request(ctx, command, method, source_col)}
  end

  defp start_lsp_editor(content, opts) do
    ctx = start_editor(content, opts)
    :ok = WorkspaceLsp.bind_editor(ctx.editor, @sync, @sync_table)
    ctx
  end

  defp start_navigation(dir, opts \\ []) do
    {origin, destination} = navigation_files(dir)

    ctx =
      start_lsp_editor(@source, [file_path: origin, project_root: Path.dirname(origin)] ++ opts)

    Buffer.move_to(ctx.buffer, {0, 6})
    {ctx, destination}
  end

  defp navigation_files(dir) do
    # ExUnit repeats reuse tmp_dir, but a dirty destination buffer can outlive
    # an Editor. Give each run its own file identities, not just fresh disk text.
    root = Path.join(dir, "navigation-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    origin = Path.join(root, "origin.txt")
    destination = Path.join(root, "dest.txt")
    File.write!(origin, @source)
    File.write!(destination, @destination)
    {origin, destination}
  end

  defp attach_client(ctx, ready_encoding, before_reply \\ fn -> :ok end) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           case ready_encoding do
             {:ok, encoding} -> Minga.LSP.Client.Metadata.publish(%{}, encoding)
             _not_ready -> :ok
           end

           send(parent, {:navigation_client_ready, self()})
           serve_requests(parent, ready_encoding, before_reply)
         end},
        id: {:navigation_client, make_ref()}
      )

    assert_receive {:navigation_client_ready, ^client}
    register_client(ctx, client)
  end

  defp register_client(ctx, client) do
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
  end

  defp send_request(ctx, command, method, source_col) do
    send_navigation_request(method, source_col, ctx, fn ->
      :ok = Minga.API.execute(command, ctx.editor)
    end)
  end

  defp send_backend_request(ctx, action_fn, method, source_col) do
    send_navigation_request(method, source_col, ctx, fn ->
      Call.replace_state(ctx.editor, action_fn)
    end)
  end

  defp send_navigation_request(method, source_col, ctx, trigger_fn) do
    uri = ctx.buffer |> Buffer.file_path() |> SyncServer.path_to_uri()
    trigger_fn.()

    assert_receive {:navigation_request, ^method,
                    %{
                      "textDocument" => %{"uri" => ^uri},
                      "position" => %{"line" => 0, "character" => ^source_col}
                    }, _caller, ref}

    ref
  end

  defp serve_requests(parent, ready_encoding, before_reply) do
    receive do
      {:"$gen_call", from, :ready_encoding} ->
        before_reply.()
        GenServer.reply(from, ready_encoding)
        serve_requests(parent, ready_encoding, fn -> :ok end)

      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{})
        serve_requests(parent, ready_encoding, before_reply)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        serve_requests(parent, ready_encoding, before_reply)

      {:"$gen_cast",
       {:request_document_async, uri, buffer, snapshot, method, params, caller, ref}} ->
        before_reply.()

        case ready_encoding do
          {:ok, encoding} ->
            {context, _documents} = WorkspaceLsp.publish_document(uri, buffer, snapshot, encoding)
            send(caller, {:lsp_document_admitted, ref, context})
            send(parent, {:navigation_request, method, params, caller, ref})

            # The response must use the request's encoding, not the client's current encoding.
            next_encoding = if encoding == :utf8, do: :utf16, else: :utf8
            serve_requests(parent, {:ok, next_encoding}, fn -> :ok end)

          {:error, _reason} = error ->
            send(parent, {:navigation_request, method, params, caller, ref})
            send(caller, {:lsp_response, ref, error})
            serve_requests(parent, error, fn -> :ok end)
        end

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, params, caller, ref}} ->
        {:ok, encoding} = ready_encoding

        context = %DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: 1,
          encoding: encoding
        }

        send(parent, {:navigation_request, method, params, caller, ref})
        GenServer.reply(from, {:ok, ref, context})

        # Detect a response path that asks the client again instead of using its request encoding.
        next_encoding = if encoding == :utf8, do: :utf16, else: :utf8
        serve_requests(parent, {:ok, next_encoding}, before_reply)

      {:"$gen_cast", {:async_request, method, params, caller, ref}} ->
        send(parent, {:navigation_request, method, params, caller, ref})
        serve_requests(parent, ready_encoding, before_reply)

      _message ->
        serve_requests(parent, ready_encoding, before_reply)
    end
  end

  defp link(%{"uri" => uri, "range" => selection}) do
    %{
      "targetUri" => uri,
      "targetRange" => %{selection | "start" => %{"line" => 1, "character" => 0}},
      "targetSelectionRange" => selection
    }
  end

  defp location(path, line, character) do
    %{
      "uri" => SyncServer.path_to_uri(path),
      "range" => %{
        "start" => %{"line" => line, "character" => character},
        "end" => %{"line" => line, "character" => character + 6}
      }
    }
  end

  defp assert_target(ctx, path), do: assert_target_buffer(active_buffer(ctx), path)

  defp assert_target_buffer(target, path) do
    assert Buffer.file_path(target) == path
    assert Buffer.content(target) == @destination
    assert {1, byte_col} = Buffer.cursor(target)
    assert byte_col == 4
    assert %{1 => <<_prefix::binary-size(^byte_col), "target">>} = Buffer.lines_at(target, [1])
  end
end
