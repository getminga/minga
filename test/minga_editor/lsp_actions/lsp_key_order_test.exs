defmodule MingaEditor.LspActions.LspKeyOrderTest do
  @moduledoc """
  Regression tests for ParserKeyOrder LSP properties: non-blocking foreground LSP waits,
  Ctrl-G wait cancellation, failed picker target retirement, SyncServer.request_document
  didChange fencing across all LSP action entry points, and {Buffer.version, ChangeLog.sequence}
  aliasing safety across undo/redo.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Command.Registry
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.LspActions
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.{BufferSource, CodeActionSource, SwitcherSource}

  @sync __MODULE__.Sync
  @sync_table __MODULE__.Clients

  setup_all do
    WorkspaceLsp.start_private!(__MODULE__, @sync, @sync_table)
  end

  @moduletag :tmp_dir
  @ctrl_g {?g, 0x02}

  test "foreground LSP wait is non-blocking, preserves causal key order, and cancels cleanly on Ctrl-G",
       %{tmp_dir: dir} do
    path = Path.join(dir, "nav.ex")
    File.write!(path, "alpha\nbeta\ngamma\n")
    ctx = start_lsp_editor("alpha\nbeta\ngamma\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    # 1) Non-blocking wait + QueueBehindWait + KeyOrder: goto_definition holds while "jjx" queues.
    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "goto_definition"}}})
    Enum.each([?j, ?j, ?x], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, ref}}
    assert is_atom(GenServer.call(ctx.editor, :api_mode))
    assert Ordered.waiting?(editor_state(ctx))
    assert buffer_cursor(ctx) == {0, 0}

    send(ctx.editor, {:lsp_response, ref, {:ok, nil}})
    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {2, 0}
    assert buffer_content(ctx) == "alpha\nbeta\namma\n"

    # 2) Ctrl-G cancels an in-flight LSP wait, sends cancel_request, and drops queued "dd".
    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "goto_definition"}}})
    Enum.each([?d, ?d], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, ref2}}
    {cp, mods} = @ctrl_g
    send(ctx.editor, {:minga_input, {:key_press, cp, mods}})
    GenServer.call(ctx.editor, :api_mode)

    assert_receive {:lsp_event, {:cancel_request, ^ref2}}
    refute Ordered.waiting?(editor_state(ctx))
    assert buffer_content(ctx) == "alpha\nbeta\namma\n"

    # Late LSP reply after Ctrl-G is safely ignored.
    send(
      ctx.editor,
      {:lsp_response, ref2,
       {:ok,
        %{
          "uri" => SyncServer.path_to_uri(path),
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 1}
          }
        }}}
    )

    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {2, 0}
  end

  test "Minga.API.execute navigation enters Ordered.admit so typing waits and navigation queues behind parser waits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "api_nav.ex")
    File.write!(path, "alpha\nbeta\ngamma\n")
    ctx = start_lsp_editor("alpha\nbeta\ngamma\n", file_path: path, project_root: dir)
    parser = start_supervised!({Minga.Test.ParserQueryFixture, self()})

    Call.replace_state(ctx.editor, fn s -> %{s | parser: %{s.parser | parser_manager: parser}} end)

    client = start_test_client(self())
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    # 1) Direct API navigation holds later edits until its LSP reply settles.
    :ok = Minga.API.execute(:goto_definition, ctx.editor)
    Enum.each([?j, ?j, ?x], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, ref}}
    assert Ordered.waiting?(editor_state(ctx))
    assert buffer_content(ctx) == "alpha\nbeta\ngamma\n"

    send(ctx.editor, {:lsp_response, ref, {:ok, nil}})
    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {2, 0}
    assert buffer_content(ctx) == "alpha\nbeta\namma\n"

    # 2) An active parser wait prevents API navigation from cutting ahead.
    BufferProcess.move_to(ctx.buffer, {0, 0})
    :ok = Minga.API.execute(:nav_parent, ctx.editor)
    buf = ctx.buffer
    assert_receive {:parser_query, reply, ^buf, _, {:structural_nav, {0, 0}, 0}, _}

    :ok = Minga.API.execute(:goto_definition, ctx.editor)
    GenServer.call(ctx.editor, :api_mode)
    assert {:parser, _} = Ordered.waiting_for(editor_state(ctx))
    refute_receive {:lsp_event, {:request_document, "textDocument/definition", _, _, _}}, 20

    GenServer.reply(reply, {:ok, nil})
    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, ref2}}
    assert {:navigation, ^ref2} = Ordered.waiting_for(editor_state(ctx))
    send(ctx.editor, {:lsp_response, ref2, {:ok, nil}})
    GenServer.call(ctx.editor, :api_mode)
    refute Ordered.waiting?(editor_state(ctx))
  end

  test "a held scan publishes without interrupting a newer LSP jump or its queued key", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "findings_during_navigation.ex")
    text = "alpha\nbeta\ngamma\n"
    File.write!(path, text)
    parent = self()
    registry = Module.concat(__MODULE__, "FindingsCommands#{System.unique_integer([:positive])}")
    start_supervised!({Registry, name: registry})

    scanner = fn input ->
      send(parent, {:scan_started, self()})

      receive do
        :finish_scan ->
          Minga.API.findings(input, "Held scan", [%{line: 0, column: 0, message: "Alpha"}])
      after
        30_000 -> {:error, :fixture_timeout}
      end
    end

    :ok =
      Registry.register(registry, :test_scan, "Test scan", fn state ->
        {:config_input_command, state, scanner}
      end)

    ctx = start_lsp_editor(text, file_path: path, project_root: dir, command_registry: registry)
    client = start_test_client(parent)
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    assert :ok = Minga.API.execute(:test_scan, ctx.editor)
    assert_receive {:scan_started, scan}

    Enum.each([?g, ?d, ?j], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))
    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snapshot, ref}}
    queued = editor_state(ctx)
    assert Ordered.waiting_for(queued) == {:navigation, ref}
    assert :queue.len(queued.interaction.ordered_input.queue) == 1
    assert buffer_cursor(ctx) == {0, 0}

    send(scan, :finish_scan)
    published = wait_until(ctx, &(&1.interaction.command_findings == nil))
    assert published.interaction.quickfix.origin =~ "Held scan"
    refute QuickfixDrawerWorkflow.focused?(published)
    assert published.interaction.ordered_input == queued.interaction.ordered_input

    location = %{
      "uri" => SyncServer.path_to_uri(path),
      "range" => %{
        "start" => %{"line" => 1, "character" => 0},
        "end" => %{"line" => 1, "character" => 1}
      }
    }

    send(ctx.editor, {:lsp_response, ref, {:ok, location}})
    assert Ordered.idle?(editor_state(ctx))
    assert buffer_cursor(ctx) == {2, 0}
  end

  test "LSP smart selection (SPC c v) holds dependent keys, cancels cleanly, and aborts macro tail on error",
       %{tmp_dir: dir} do
    path = Path.join(dir, "select.ex")
    File.write!(path, "hello world\nkeep me\n")
    ctx = start_lsp_editor("hello world\nkeep me\n", file_path: path, project_root: dir)

    client = start_test_client(self())
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    # 1) Held LSP selectionRange reply queues `x` until Visual mode is active on the selection.
    Enum.each([?\s, ?c, ?v, ?x], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event, {:request_document, "textDocument/selectionRange", _, _snap, ref}}
    assert Ordered.waiting_for(editor_state(ctx)) == {:selection, ref}
    assert Minga.API.mode(ctx.editor) == :normal
    assert buffer_content(ctx) == "hello world\nkeep me\n"

    range_reply = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        }
      }
    ]

    deliver_client_response(ctx, client, ref, {:ok, range_reply})
    assert Minga.API.mode(ctx.editor) == :normal
    assert buffer_content(ctx) == " world\nkeep me\n"

    # 2) Ctrl-G cancels in-flight LSP smart selection and drops queued `x`.
    Enum.each([?\s, ?c, ?v, ?x], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/selectionRange", _, _snap, ref_cancel}}

    {cp, mods} = @ctrl_g
    send(ctx.editor, {:minga_input, {:key_press, cp, mods}})
    GenServer.call(ctx.editor, :api_mode)
    assert_receive {:lsp_event, {:cancel_request, ^ref_cancel}}
    refute Ordered.waiting?(editor_state(ctx))
    assert buffer_content(ctx) == " world\nkeep me\n"

    # 3) Macro replay qa<SPC>cvxq awaits LSP selectionRange before replaying `x`, and aborts `x` on error.
    BufferProcess.replace_content(ctx.buffer, "hello world\nkeep me\n")
    BufferProcess.move_to(ctx.buffer, {0, 0})

    Enum.each(
      [?q, ?a, ?\s, ?c, ?v],
      &send(ctx.editor, {:minga_input, {:key_press, &1, 0}})
    )

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/selectionRange", _, _snap, ref_rec}}

    deliver_client_response(ctx, client, ref_rec, {:ok, range_reply})

    Enum.each([?x, ?q], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))
    GenServer.call(ctx.editor, :api_mode)
    assert buffer_content(ctx) == " world\nkeep me\n"

    # Replay on success deletes "hello".
    BufferProcess.replace_content(ctx.buffer, "hello world\nkeep me\n")
    BufferProcess.move_to(ctx.buffer, {0, 0})
    Enum.each([?@, ?a], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/selectionRange", _, _snap, ref_play_ok}}

    assert Ordered.waiting_for(editor_state(ctx)) == {:selection, ref_play_ok}
    deliver_client_response(ctx, client, ref_play_ok, {:ok, range_reply})
    assert buffer_content(ctx) == " world\nkeep me\n"

    # Replay when selectionRange errors aborts `x` cleanly without deleting in Normal mode,
    # while trailing physical keys `jA!` still run.
    BufferProcess.replace_content(ctx.buffer, "hello world\nkeep me\n")
    BufferProcess.move_to(ctx.buffer, {0, 0})
    Enum.each([?@, ?a, ?j, ?A, ?!, 27], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/selectionRange", _, _snap, ref_play_err}}

    deliver_client_response(ctx, client, ref_play_err, {:error, :unavailable})
    state = editor_state(ctx)
    refute MingaEditor.MacroRecorder.replaying?(state.workspace.editing.macro_recorder)
    assert buffer_content(ctx) == "hello world\nkeep me!\n"

    # A real client exit after its admission receipt must not run the parser
    # as a substitute for the failed macro command.
    parser = start_supervised!({Minga.Test.ParserQueryFixture, self()})

    Call.replace_state(ctx.editor, fn s -> %{s | parser: %{s.parser | parser_manager: parser}} end)

    :ok = Buffer.replace_content(ctx.buffer, "hello world\nkeep me\n")
    :ok = Buffer.move_to(ctx.buffer, {0, 0})
    send_keys_sync(ctx, "@ajA!<Esc>")

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/selectionRange", _, _, ref_exit}}

    worker = editor_state(ctx).lsp.async_workers[ref_exit]
    monitor = Process.monitor(worker)
    SyncServer.remove_buffer(ctx.buffer, @sync_table)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    Call.state(ctx.editor)

    refute_received {:parser_query, _, _, _, _, _}
    assert buffer_content(ctx) == "hello world\nkeep me!\n"
  end

  test "a same-pane API motion invalidates smart selection without dropping queued typing",
       %{tmp_dir: dir} do
    path = Path.join(dir, "select_caret.ex")
    File.write!(path, "hello world\n")
    ctx = start_lsp_editor("hello world\n", file_path: path)
    client = start_test_client(self())
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    send_keys_sync(ctx, "<Space>cvx")
    assert_receive {:lsp_event, {:request_document, "textDocument/selectionRange", _, _, ref}}
    assert buffer_content(ctx) == "hello world\n"

    :ok = Minga.API.execute(:move_right, ctx.editor)
    assert_receive {:lsp_event, {:cancel_request, ^ref}}
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "hllo world\n"
  end

  test "failed find_references picker retires queued picker keys without leaking them as buffer edits",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "refs.ex")
    File.write!(path, "alpha\nbeta\n")
    ctx = start_lsp_editor("alpha\nbeta\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "find_references"}}})
    Enum.each([?d, ?d], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    assert_receive {:lsp_event, {:request_document, "textDocument/references", _, _snap, ref}}
    send(ctx.editor, {:lsp_response, ref, {:ok, [%{}, %{}]}})
    GenServer.call(ctx.editor, :api_mode)

    refute picker_open?(ctx)
    assert buffer_content(ctx) == "alpha\nbeta\n"
  end

  test "LspFencedWithSync flushes pending didChange before request_document on all LSP actions",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "fenced.ex")
    File.write!(path, "v0\n")
    ctx = start_lsp_editor("v0\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    actions = [
      {"textDocument/references", fn s -> LspActions.find_references(s) end},
      {"textDocument/documentSymbol", fn s -> LspActions.document_symbols(s) end},
      {"textDocument/codeLens", fn s -> LspActions.code_lens(s) end},
      {"textDocument/inlayHint", fn s -> LspActions.inlay_hints(s) end},
      {"textDocument/definition", fn s -> LspActions.goto_definition(s) end},
      {"textDocument/prepareRename", fn s -> LspActions.prepare_rename(s) end},
      {"textDocument/documentHighlight", fn s -> LspActions.document_highlight(s) end},
      {"textDocument/prepareCallHierarchy", fn s -> LspActions.prepare_call_hierarchy(s) end},
      {"textDocument/selectionRange", fn s -> LspActions.selection_range(s) end},
      {"textDocument/codeAction", fn s -> LspActions.code_action(s) end},
      {"textDocument/rename", fn s -> LspActions.rename(s, "renamed") end},
      {"textDocument/formatting", fn s -> Formatting.format_buffer(s) end},
      {"textDocument/hover", fn s -> CodeHoverWorkflow.open_cursor(s) end}
    ]

    for {expected_method, idx} <- Enum.with_index(actions, 1) do
      {method, action_fn} = expected_method
      text = "v#{idx}\n"
      :ok = BufferProcess.replace_content(ctx.buffer, text)
      {ver, seq} = Buffer.sync_revision(ctx.buffer)

      send(
        @sync,
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{
           buffer: ctx.buffer,
           source: :user,
           sequence: seq,
           version: ver,
           delta: nil
         }}
      )

      Call.state(@sync)
      Call.replace_state(ctx.editor, action_fn)

      assert_receive {:lsp_event, next_event}
                     when elem(next_event, 0) in [:did_change, :request_document]

      assert next_event == {:did_change, text}
      assert_receive {:lsp_event, {:request_document, ^method, _params, snap, _ref}}
      assert snap.content == text

      # Cancel any navigation wait cleanly between actions.
      send(ctx.editor, {:minga_input, {:key_press, elem(@ctrl_g, 0), elem(@ctrl_g, 1)}})
      GenServer.call(ctx.editor, :api_mode)
      drain_lsp_events()
    end
  end

  test "ExactSequenceCorrelation rejects stale {0, 0} LSP replies and textobject commits after edit+undo aliases version back to 0",
       %{tmp_dir: dir} do
    path = Path.join(dir, "alias.ex")
    File.write!(path, "def foo, do: :ok\n")
    ctx = start_lsp_editor("def foo, do: :ok\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    # Initial state at {version=0, sequence=0}.
    assert Buffer.sync_revision(ctx.buffer) == {0, 0}
    :ok = Minga.API.execute(:goto_definition, ctx.editor)
    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, snap0, ref0}}
    assert {snap0.version, snap0.sequence} == {0, 0}

    # Edit (-> {1, 1}) then undo back to original text, which aliases Buffer.version back to 0!
    :ok = BufferProcess.move_to(ctx.buffer, {0, 4})
    :ok = BufferProcess.insert_text(ctx.buffer, "X")
    assert BufferProcess.version(ctx.buffer) == 1
    :ok = BufferProcess.undo(ctx.buffer)

    assert BufferProcess.version(ctx.buffer) == 0
    assert Buffer.sync_revision(ctx.buffer) == {0, 2}
    assert BufferProcess.cursor(ctx.buffer) == {0, 4}

    # Reply from ref0 (version=0, sequence=0) must be rejected because sequence 0 != 2.
    send(
      ctx.editor,
      {:lsp_response, ref0,
       {:ok,
        %{
          "uri" => SyncServer.path_to_uri(path),
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 1}
          }
        }}}
    )

    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {0, 4}

    # Verify Buffer.apply_text_object_at_snapshot also rejects aliased {path, 0, 0} when at {path, 0, 2}.
    assert {:error, :stale} =
             Buffer.apply_text_object_at_snapshot(
               ctx.buffer,
               {path, 0, 0},
               :delete,
               {:charwise, {0, 0}, {0, 3}}
             )

    assert {:operated, :charwise, "def ", {{0, 0}, {0, 3}}} =
             Buffer.apply_text_object_at_snapshot(
               ctx.buffer,
               {path, 0, 2},
               :delete,
               {:charwise, {0, 0}, {0, 3}}
             )

    # Also prove LspEventHandler direct dispatch rejects {0, 0} against {0, 2}.
    state = editor_state(ctx)
    {next, _} = LspEventHandler.handle(state, {:lsp_response, ref0, {:ok, nil}})
    assert next.workspace.buffers.active == ctx.buffer

    # Verify Buffer.replace_byte_range_if_snapshot (used by Editing.join_rows) rejects {path, 0, 0} after undo aliasing.
    assert {:error, :stale} =
             Buffer.replace_byte_range_if_snapshot(ctx.buffer, {path, 0, 0}, {0, 0}, 3, "xyz")

    # Verify CodeHoverWorkflow.source_edited dismisses a hover even when edit+undo aliases version back to hover_ver.
    hover_state = CodeHoverWorkflow.open_cursor(state)
    popup = MingaEditor.Shell.Runtime.state(hover_state.shell_runtime).hover_popup
    %{version: hover_ver, sequence: hover_seq} = popup.code_source
    render_snap_before = Buffer.render_snapshot(ctx.buffer, 0, 1)
    inspection_before = Buffer.inspection_snapshot(ctx.buffer, 0, 1, {0, 0})
    assert inspection_before.sequence == hover_seq

    snap_before = Buffer.file_sync_revision(ctx.buffer)
    {:ok, _} = Buffer.replace_byte_range_if_snapshot(ctx.buffer, snap_before, {0, 0}, 0, "Y")
    :ok = BufferProcess.undo(ctx.buffer)
    {^hover_ver, aliased_seq} = Buffer.sync_revision(ctx.buffer)
    assert aliased_seq > hover_seq
    assert Buffer.inspection_snapshot(ctx.buffer, 0, 1, {0, 0}).sequence == aliased_seq

    assert {:error, :stale} =
             Buffer.move_to_if_snapshot(
               ctx.buffer,
               {render_snap_before.file_path, render_snap_before.version,
                render_snap_before.change_sequence},
               {0, 0}
             )

    assert {:dismissed, _dismissed} =
             CodeHoverWorkflow.source_edited(hover_state, ctx.buffer, aliased_seq)

    refute CodeHoverWorkflow.source_live?(hover_state, popup.code_source)
    fresh_hover = CodeHoverWorkflow.open_cursor(hover_state)
    fresh_popup = MingaEditor.Shell.Runtime.state(fresh_hover.shell_runtime).hover_popup
    assert CodeHoverWorkflow.source_live?(fresh_hover, fresh_popup.code_source)

    refute CodeHoverWorkflow.source_live?(fresh_hover, %{
             fresh_popup.code_source
             | sequence: hover_seq
           })
  end

  test "LspActions and CompletionHandling signatureHelp do not block Editor when SyncServer is suspended",
       %{tmp_dir: dir} do
    path = Path.join(dir, "non_blocking_lsp.ex")
    File.write!(path, "foo(\nbar\nbaz\n")
    ctx = start_lsp_editor("foo(\nbar\nbaz\n", file_path: path, project_root: dir)
    parent = self()
    client = start_test_client(parent)
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    :sys.suspend(@sync)

    on_exit(fn ->
      try do
        :sys.resume(@sync)
      catch
        :exit, _ -> :ok
      end
    end)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "goto_definition"}}})
    Enum.each([?j, ?j], &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))

    # Editor responds immediately to GenServer calls while SyncServer is suspended!
    assert is_atom(GenServer.call(ctx.editor, :api_mode))
    assert Ordered.waiting?(editor_state(ctx))
    assert buffer_cursor(ctx) == {0, 0}

    :sys.resume(@sync)

    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, nav_ref}}

    send(ctx.editor, {:lsp_response, nav_ref, {:ok, nil}})
    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {2, 0}

    # SignatureHelp also admits via SyncServer.request_document_async without blocking Editor.
    :sys.suspend(@sync)
    BufferProcess.move_to(ctx.buffer, {0, 4})

    Call.replace_state(ctx.editor, fn state ->
      state = %{
        state
        | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)
      }

      MingaEditor.CompletionHandling.maybe_handle(state, true, ?(, 0)
    end)

    assert is_atom(GenServer.call(ctx.editor, :api_mode))
    :sys.resume(@sync)

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/signatureHelp", _, _snap, _sig_ref}}
  end

  test "code_action, rename, selection_range, formatting, and supports_capability? never block when SyncServer and Client are suspended",
       %{tmp_dir: dir} do
    path = Path.join(dir, "nonblocking.ex")
    File.write!(path, "alpha()\n")
    ctx = start_lsp_editor("alpha()\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.SuspendableClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    :sys.suspend(@sync)
    :sys.suspend(client)

    try do
      for action_fn <- [
            &LspActions.code_action/1,
            &LspActions.rename(&1, "beta"),
            &LspActions.selection_range/1,
            &Formatting.format_buffer/1,
            &LspActions.code_lens/1
          ] do
        Call.replace_state(ctx.editor, action_fn)
        assert is_atom(GenServer.call(ctx.editor, :api_mode))
      end

      assert map_size(editor_state(ctx).lsp.async_workers) >= 4
    after
      :sys.resume(client)
      :sys.resume(@sync)
    end

    for expected_method <- [
          "textDocument/codeAction",
          "textDocument/rename",
          "textDocument/selectionRange",
          "textDocument/formatting",
          "textDocument/codeLens"
        ] do
      assert_receive {:lsp_event, {:request_document, ^expected_method, _, _snap, _ref}}
    end

    # Closing/retiring the buffer cancels remaining in-flight async workers cleanly.
    other = start_supervised!({BufferProcess, content: "other\n"}, id: :other_retire_buf)
    workers = Map.values(editor_state(ctx).lsp.async_workers)
    assert workers != []
    monitors = Enum.map(workers, &Process.monitor/1)

    Call.replace_state(ctx.editor, fn state ->
      buffers = %MingaEditor.State.Buffers{
        active: ctx.buffer,
        list: [ctx.buffer, other],
        active_index: 0
      }

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      MingaEditor.Handlers.BufferRegistry.remove_retired_buffer(state, ctx.buffer)
    end)

    for mon <- monitors do
      assert_receive {:DOWN, ^mon, :process, _pid, _reason}
    end
  end

  test "retiring a buffer cancels its held hover without showing late docs in the replacement", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hover_retire.ex")
    File.write!(path, "alpha\n")
    ctx = start_lsp_editor("alpha\n", file_path: path, project_root: dir)
    client = start_test_client(self())
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    Call.replace_state(ctx.editor, &CodeHoverWorkflow.open_cursor/1)
    assert_receive {:lsp_event, {:request_document, "textDocument/hover", _, _, hover_ref}}

    other = start_supervised!({BufferProcess, content: "other\n"}, id: :hover_retire_other_buf)

    Call.replace_state(ctx.editor, fn state ->
      buffers = %MingaEditor.State.Buffers{
        active: ctx.buffer,
        list: [ctx.buffer, other],
        active_index: 0
      }

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_buffers(state.workspace, buffers)
      }

      MingaEditor.Handlers.BufferRegistry.remove_retired_buffer(state, ctx.buffer)
    end)

    assert_receive {:lsp_event, {:cancel_request, ^hover_ref}}
    send(ctx.editor, {:lsp_response, hover_ref, {:ok, %{"contents" => "Retired buffer docs"}}})

    state = editor_state(ctx)
    assert state.workspace.buffers.active == other
    assert %{hover_popup: nil, pending_hover: nil} = Runtime.state(state.shell_runtime)
  end

  test "live MingaEditor forwards admissions for code actions, rename, selection, and navigation after edits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "admitted_live.ex")
    File.write!(path, "alpha\n")
    ctx = start_lsp_editor("alpha\n", file_path: path, project_root: dir)
    parent = self()
    uri = SyncServer.path_to_uri(path)

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    # First open/admit at version 1 so any subsequent edit advances wire version >= 2.
    send(ctx.editor, {:minga_input, {:key_press, ?i, 0}})
    Enum.each(~c"beta ", &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))
    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)
    SyncServer.open_document(ctx.buffer, @sync)

    # 1) code_action after edit: Editor must apply {:lsp_document_admitted, ref, context} (lsp_version >= 2).
    Call.replace_state(ctx.editor, &LspActions.code_action/1)

    assert_receive {:admitted_request, "textDocument/codeAction", action_ref, caller,
                    action_lsp_ver}

    assert action_lsp_ver >= 2
    assert is_pid(caller)

    send(
      caller,
      {:lsp_response, action_ref,
       {:ok,
        [
          %{
            "title" => "Fix it",
            "kind" => "quickfix",
            "command" => %{"command" => "test.fix"}
          }
        ]}}
    )

    state =
      wait_until(ctx, fn s ->
        match?(
          {:picker,
           %{picker_ui: %{picker: %{items: [%{label: "Fix it", group: "Quick Fixes"}]}}}},
          MingaEditor.Shell.Runtime.state(s.shell_runtime).modal
        )
      end)

    assert {:picker,
            %{picker_ui: %{picker: %{items: [%{label: "Fix it", group: "Quick Fixes"}]}}}} =
             MingaEditor.Shell.Runtime.state(state.shell_runtime).modal

    # Selecting the action validates DocumentContext wire version via Client.Metadata without calling Client.
    send(ctx.editor, {:minga_input, {:key_press, 13, 0}})
    assert_receive {:executed_lsp_command, "test.fix"}

    # 2) rename after edit: Editor must apply {:lsp_document_admitted, ref, context} before workspace edit arrives.
    Call.replace_state(ctx.editor, &LspActions.rename(&1, "gamma"))

    assert_receive {:admitted_request, "textDocument/rename", rename_ref, rename_caller,
                    rename_lsp_ver}

    assert rename_lsp_ver >= 2

    send(
      rename_caller,
      {:lsp_response, rename_ref,
       {:ok,
        %{
          "changes" => %{
            uri => [
              %{
                "range" => %{
                  "start" => %{"line" => 0, "character" => 0},
                  "end" => %{"line" => 0, "character" => 4}
                },
                "newText" => "gamma"
              }
            ]
          }
        }}}
    )

    wait_until(ctx, fn _s -> String.starts_with?(buffer_content(ctx), "gamma ") end)
    assert String.starts_with?(buffer_content(ctx), "gamma ")

    # 3) selection_range after rename edit: must succeed at lsp_version >= 3 via forwarded admission.
    BufferProcess.move_to(ctx.buffer, {0, 0})
    Call.replace_state(ctx.editor, &LspActions.selection_range/1)

    assert_receive {:admitted_request, "textDocument/selectionRange", sel_ref, sel_caller,
                    sel_lsp_ver}

    assert sel_lsp_ver > rename_lsp_ver

    send(
      sel_caller,
      {:lsp_response, sel_ref,
       {:ok,
        [
          %{
            "range" => %{
              "start" => %{"line" => 0, "character" => 0},
              "end" => %{"line" => 0, "character" => 5}
            }
          }
        ]}}
    )

    state = wait_until(ctx, fn s -> s.lsp.selection_chain != nil end)
    assert Minga.Editing.mode(state) == :visual

    destination = Path.join(dir, "admitted_definition.ex")
    File.write!(destination, "destination\n")
    send_keys_sync(ctx, "<Esc>")
    :ok = Minga.API.execute(:goto_definition, ctx.editor)

    assert_receive {:admitted_request, "textDocument/definition", nav_ref, nav_worker,
                    nav_lsp_ver}

    assert nav_lsp_ver >= sel_lsp_ver

    location = %{
      "uri" => SyncServer.path_to_uri(destination),
      "range" => %{
        "start" => %{"line" => 0, "character" => 2},
        "end" => %{"line" => 0, "character" => 3}
      }
    }

    deliver_workspace_reply(ctx, nav_worker, nav_ref, {:ok, location})

    live = active_buffer(ctx)
    refute live == ctx.buffer
    on_exit(fn -> Buffer.close_if_clean(live) end)
    assert Buffer.file_path(live) == destination
    assert Buffer.cursor(live) == {0, 2}
  end

  test "delayed code_action reply is fenced by focus epoch, pane/UI owner, and visual selection",
       %{tmp_dir: dir} do
    path = Path.join(dir, "code_action_fence.ex")
    File.write!(path, "alpha beta\n")
    ctx = start_lsp_editor("alpha beta\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
    SyncServer.open_document(ctx.buffer, @sync)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "split_vertical"}}})
    GenServer.call(ctx.editor, :api_mode)
    assert map_size(editor_state(ctx).workspace.windows.map) == 2

    action_payload = [
      %{
        "title" => "Fix fence",
        "kind" => "quickfix",
        "command" => %{"command" => "test.fix"}
      }
    ]

    # 1) Switching to sibling split showing same buffer and cursor blocks delayed code_action picker.
    first_window = editor_state(ctx).workspace.windows.active
    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", ref1, caller1, _ver}

    sibling =
      editor_state(ctx).workspace.windows.map
      |> Map.keys()
      |> Enum.find(&(&1 != first_window))

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, sibling)
            )
      }
    end)

    send(caller1, {:lsp_response, ref1, {:ok, action_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Runtime.state(editor_state(ctx).shell_runtime).modal == :none

    # 2) Returning to original pane showing same buffer/cursor has a new focus epoch, so reply is ignored.
    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", ref2, caller2, _ver}

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, first_window)
            )
      }
      |> Ordered.track_focus()
    end)

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, sibling)
            )
      }
      |> Ordered.track_focus()
    end)

    send(caller2, {:lsp_response, ref2, {:ok, action_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Runtime.state(editor_state(ctx).shell_runtime).modal == :none

    # 3) Opening another picker blocks delayed code_action from replacing the UI owner.
    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", ref3, caller3, _ver}

    Call.replace_state(ctx.editor, &PickerUI.open(&1, BufferSource))

    assert {:picker, %{picker_ui: %{source: BufferSource}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send(caller3, {:lsp_response, ref3, {:ok, action_payload}})
    GenServer.call(ctx.editor, :api_mode)

    assert {:picker, %{picker_ui: %{source: BufferSource}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)
    assert Runtime.state(editor_state(ctx).shell_runtime).modal == :none

    # 4) Changing Visual selection type/range blocks delayed code_action reply.
    send(ctx.editor, {:minga_input, {:key_press, ?v, 0}})
    GenServer.call(ctx.editor, :api_mode)
    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", ref4, caller4, _ver}

    send(ctx.editor, {:minga_input, {:key_press, ?l, 0}})
    GenServer.call(ctx.editor, :api_mode)

    send(caller4, {:lsp_response, ref4, {:ok, action_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Runtime.state(editor_state(ctx).shell_runtime).modal == :none

    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)

    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", leader_ref, leader_caller, _}
    send_keys_sync(ctx, "<Space>")
    deliver_workspace_reply(ctx, leader_caller, leader_ref, {:ok, action_payload})
    refute picker_open?(ctx)
    send_keys_sync(ctx, "bb")

    assert {:picker, %{picker_ui: %{source: SwitcherSource, picker: %{title: "Find file"}}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send_keys_sync(ctx, "<Esc>")

    # 5) Unchanged focus still opens CodeActionSource picker.
    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", ref5, caller5, _ver}
    send(caller5, {:lsp_response, ref5, {:ok, action_payload}})

    state =
      wait_until(ctx, fn s ->
        match?(
          {:picker, %{picker_ui: %{source: CodeActionSource}}},
          Runtime.state(s.shell_runtime).modal
        )
      end)

    assert {:picker, %{picker_ui: %{source: CodeActionSource}}} =
             Runtime.state(state.shell_runtime).modal
  end

  test "delayed prepare_rename reply is fenced by focus epoch, pane/UI owner, and visual selection",
       %{tmp_dir: dir} do
    path = Path.join(dir, "prepare_rename_fence.ex")
    File.write!(path, "alpha beta\n")
    ctx = start_lsp_editor("alpha beta\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
    SyncServer.open_document(ctx.buffer, @sync)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "split_vertical"}}})
    GenServer.call(ctx.editor, :api_mode)
    assert map_size(editor_state(ctx).workspace.windows.map) == 2

    first_window = editor_state(ctx).workspace.windows.active

    sibling =
      editor_state(ctx).workspace.windows.map
      |> Map.keys()
      |> Enum.find(&(&1 != first_window))

    prepare_payload = %{"placeholder" => "renamed"}

    # 1) Switching to sibling split showing same buffer and cursor blocks prepareRename command mode.
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", ref1, caller1, _ver}

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, sibling)
            )
      }
    end)

    send(caller1, {:lsp_response, ref1, {:ok, prepare_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Minga.Editing.mode(editor_state(ctx)) == :normal

    # 2) Switching away and back to same pane/buffer/cursor bumps focus epoch and blocks reply.
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", ref2, caller2, _ver}

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, first_window)
            )
      }
      |> Ordered.track_focus()
    end)

    Call.replace_state(ctx.editor, fn s ->
      %{
        s
        | workspace:
            MingaEditor.Session.State.set_windows(
              s.workspace,
              Windows.set_active(s.workspace.windows, sibling)
            )
      }
      |> Ordered.track_focus()
    end)

    send(caller2, {:lsp_response, ref2, {:ok, prepare_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Minga.Editing.mode(editor_state(ctx)) == :normal

    # 3) Opening a picker prevents delayed prepareRename from stealing focus into command mode.
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", ref3, caller3, _ver}

    Call.replace_state(ctx.editor, &PickerUI.open(&1, BufferSource))

    assert {:picker, %{picker_ui: %{source: BufferSource}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send(caller3, {:lsp_response, ref3, {:ok, prepare_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Minga.Editing.mode(editor_state(ctx)) == :normal

    assert {:picker, %{picker_ui: %{source: BufferSource}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)

    # 4) Changing Visual selection (anchor/type or range) prevents delayed prepareRename from entering command mode.
    send(ctx.editor, {:minga_input, {:key_press, ?v, 0}})
    GenServer.call(ctx.editor, :api_mode)
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", ref4, caller4, _ver}

    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    send(ctx.editor, {:minga_input, {:key_press, ?V, 0}})
    GenServer.call(ctx.editor, :api_mode)

    send(caller4, {:lsp_response, ref4, {:ok, prepare_payload}})
    GenServer.call(ctx.editor, :api_mode)
    assert Minga.Editing.mode(editor_state(ctx)) == :visual

    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)

    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", leader_ref, leader_caller, _}
    send_keys_sync(ctx, "<Space>")
    deliver_workspace_reply(ctx, leader_caller, leader_ref, {:ok, prepare_payload})
    assert editor_mode(ctx) == :normal
    send_keys_sync(ctx, "bb")

    assert {:picker, %{picker_ui: %{source: SwitcherSource, picker: %{title: "Find file"}}}} =
             Runtime.state(editor_state(ctx).shell_runtime).modal

    send_keys_sync(ctx, "<Esc>")

    # 5) Unchanged focus still enters command rename prompt.
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", ref5, caller5, _ver}
    send(caller5, {:lsp_response, ref5, {:ok, prepare_payload}})

    state = wait_until(ctx, fn s -> Minga.Editing.mode(s) == :command end)
    assert Minga.Editing.mode(state) == :command
  end

  test "delayed workspace prompts leave the newer smart selection and its queued key alone",
       %{tmp_dir: dir} do
    path = Path.join(dir, "workspace_reply_order.ex")
    File.write!(path, "alpha beta\n")
    ctx = start_lsp_editor("alpha beta\n", file_path: path, project_root: dir)

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, self())
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
    SyncServer.open_document(ctx.buffer, @sync)

    Call.replace_state(ctx.editor, &LspActions.code_action/1)
    assert_receive {:admitted_request, "textDocument/codeAction", action_ref, action_worker, _}
    Call.replace_state(ctx.editor, &LspActions.prepare_rename/1)
    assert_receive {:admitted_request, "textDocument/prepareRename", rename_ref, rename_worker, _}

    send_keys_sync(ctx, "<Space>cvx")

    assert_receive {:admitted_request, "textDocument/selectionRange", sel_ref, sel_worker, _}
    assert Ordered.waiting_for(editor_state(ctx)) == {:selection, sel_ref}

    action = %{"title" => "Fix fence", "command" => %{"command" => "test.fix"}}
    deliver_workspace_reply(ctx, action_worker, action_ref, {:ok, [action]})
    deliver_workspace_reply(ctx, rename_worker, rename_ref, {:ok, %{"placeholder" => "renamed"}})

    refute picker_open?(ctx)
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "alpha beta\n"

    range = %{
      "start" => %{"line" => 0, "character" => 0},
      "end" => %{"line" => 0, "character" => 5}
    }

    deliver_workspace_reply(ctx, sel_worker, sel_ref, {:ok, [%{"range" => range}]})
    assert buffer_content(ctx) == " beta\n"
  end

  test "a delayed versioned rename cannot edit a replacement buffer at the same URI and wire version",
       %{tmp_dir: dir} do
    source_path = Path.join(dir, "rename_source.ex")
    target_path = Path.join(dir, "rename_target.ex")
    File.write!(source_path, "old_name\n")
    File.write!(target_path, "old_name\n")
    ctx = start_lsp_editor("old_name\n", file_path: source_path)
    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, self())
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    :ok = Minga.API.open(target_path, ctx.editor)
    original = active_buffer(ctx)
    uri = SyncServer.path_to_uri(target_path)
    Client.did_open(client, uri, "elixir", original, Buffer.text_snapshot(original))
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    Call.replace_state(ctx.editor, &LspActions.rename(&1, "new_name"))
    assert_receive {:admitted_request, "textDocument/rename", ref, worker, _}
    :ok = GenServer.stop(original)

    :ok = Minga.API.open(target_path, ctx.editor)
    replacement = active_buffer(ctx)
    refute replacement == original
    Client.did_open(client, uri, "elixir", replacement, Buffer.text_snapshot(replacement))
    Call.state(client)
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == ctx.buffer

    {_, revision, sequence} = Buffer.file_sync_revision(replacement)

    assert Metadata.validate_document_version(client, uri, 1, replacement, revision, sequence) ==
             :ok

    edit = %{
      "documentChanges" => [
        %{
          "textDocument" => %{"uri" => uri, "version" => 1},
          "edits" => [rename_text_edit()]
        }
      ]
    }

    deliver_workspace_reply(ctx, worker, ref, {:ok, edit})
    assert Buffer.content(replacement) == "old_name\n"

    assert %{status: :error, message: message} =
             OperationFeedback.selected(editor_state(ctx).feedback.operation_feedback)

    assert message =~ "target document changed"
  end

  test "a confirmed rename edits an unopened secondary file without replacing the focused split",
       %{tmp_dir: dir} do
    source_path = Path.join(dir, "rename_primary.ex")
    secondary_path = Path.join(dir, "rename_secondary.ex")
    File.write!(source_path, "old_name\n")
    File.write!(secondary_path, "old_name\n")
    ctx = start_lsp_editor("old_name\n", file_path: source_path)
    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, self())
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)
    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)

    send_gui_action_sync(ctx, {:execute_command, "split_vertical"})
    origin = active_window_id(ctx)
    Call.replace_state(ctx.editor, &LspActions.rename(&1, "new_name"))
    assert_receive {:admitted_request, "textDocument/rename", ref, worker, _}
    send_gui_action_sync(ctx, {:execute_command, "window_right"})
    sibling = active_window_id(ctx)
    refute sibling == origin
    assert active_window_buffer(ctx) == ctx.buffer

    edit = %{"changes" => %{SyncServer.path_to_uri(secondary_path) => [rename_text_edit()]}}
    deliver_workspace_reply(ctx, worker, ref, {:ok, edit})

    assert active_window_id(ctx) == sibling
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_buffer(ctx) == ctx.buffer
    assert {:ok, secondary} = Buffer.editable_file_owner(secondary_path)
    assert Buffer.content(secondary) == "new_name\n"
    on_exit(fn -> if Process.alive?(secondary), do: GenServer.stop(secondary) end)
  end

  test "retiring a buffer settles pending rename/references feedback, active ordered wait timers, and native Save-and-Quit :saving once",
       %{tmp_dir: dir} do
    path = Path.join(dir, "retire_settle.ex")
    File.write!(path, "alpha\nbeta\n")
    ctx = start_lsp_editor("alpha\nbeta\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
    SyncServer.open_document(ctx.buffer, @sync)

    {:ok, true} = BufferProcess.set_option(ctx.buffer, :format_on_save, true)
    :ok = BufferProcess.insert_text(ctx.buffer, "dirty ")

    other = start_supervised!({BufferProcess, content: "other\n"}, id: :retire_settle_other_buf)
    port = start_retire_lifecycle_port(parent)

    Call.replace_state(ctx.editor, fn s ->
      buffers = %Buffers{active: ctx.buffer, list: [ctx.buffer, other], active_index: 0}

      %{
        s
        | frontend: %{s.frontend | port_manager: port},
          workspace: MingaEditor.Session.State.set_buffers(s.workspace, buffers)
      }
    end)

    Call.replace_state(ctx.editor, fn s ->
      s = BufferManagement.handle_application_quit_request(s, 91)
      s = BufferManagement.handle_application_quit_decision(s, 91, :save)
      LspActions.rename(s, "renamed")
    end)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "find_references"}}})
    GenServer.call(ctx.editor, :api_mode)

    assert_receive {:retire_lifecycle_attempt, <<0x1A, _::binary>>}

    assert_receive {:admitted_request, "textDocument/formatting", format_ref, _fmt_caller, _}
    assert_receive {:admitted_request, "textDocument/rename", _ren_ref, _ren_caller, _}
    assert_receive {:admitted_request, "textDocument/references", nav_ref, _nav_caller, _}

    before = editor_state(ctx)
    assert before.session.application_quit == {:saving, 91}
    assert {:navigation, ^nav_ref} = Ordered.waiting_for(before)
    assert {:ok, format_op} = MingaEditor.State.LSP.fetch_format(before.lsp, format_ref)

    active_ids =
      before.feedback.operation_feedback.operations
      |> Map.values()
      |> Enum.filter(&OperationFeedback.active?(before.feedback.operation_feedback, &1.id))
      |> Enum.map(& &1.id)

    assert [_rename_id, _refs_id] = active_ids

    Call.replace_state(ctx.editor, &BufferRegistry.remove_retired_buffer(&1, ctx.buffer))
    after_retire = editor_state(ctx)

    # Every active feedback operation (rename + references) settled once as :stale.
    for id <- active_ids do
      refute OperationFeedback.active?(after_retire.feedback.operation_feedback, id)
      assert after_retire.feedback.operation_feedback.operations[id].status == :stale
    end

    # Ordered wait and all FormatOperation timers are cancelled.
    refute Ordered.waiting?(after_retire)

    for timer <- MingaEditor.State.LSP.FormatOperation.timer_refs(format_op) do
      assert Process.read_timer(timer) == false
    end

    # Native Save-and-Quit :saving settled with :save_failed exactly once.
    assert after_retire.session.application_quit == :idle
    assert_receive {:retire_lifecycle_attempt, <<0x1A, _::binary>>}

    # A repeat retirement or late timeout/response settles nothing a second time.
    Call.replace_state(ctx.editor, &BufferRegistry.remove_retired_buffer(&1, ctx.buffer))
    send(ctx.editor, {:lsp_format_timeout, format_ref})
    send(ctx.editor, {:lsp_response, format_ref, {:ok, []}})
    send(ctx.editor, {:ordered_input_timeout, {:navigation, nav_ref}})
    GenServer.call(ctx.editor, :api_mode)

    refute_receive {:retire_lifecycle_attempt, _}, 30
  end

  test "retiring a buffer clears an active Ordered LSP selection wait", %{tmp_dir: dir} do
    path = Path.join(dir, "retire_selection.ex")
    File.write!(path, "alpha\n")
    ctx = start_lsp_editor("alpha\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client], @sync_table)
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer, @sync_table) end)
    SyncServer.open_document(ctx.buffer, @sync)

    other = start_supervised!({BufferProcess, content: "other\n"}, id: :retire_sel_other_buf)

    Call.replace_state(ctx.editor, fn s ->
      buffers = %Buffers{active: ctx.buffer, list: [ctx.buffer, other], active_index: 0}
      %{s | workspace: MingaEditor.Session.State.set_buffers(s.workspace, buffers)}
    end)

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "selection_expand"}}})
    assert_receive {:admitted_request, "textDocument/selectionRange", sel_ref, _caller, _}
    assert {:selection, ^sel_ref} = Ordered.waiting_for(editor_state(ctx))

    Call.replace_state(ctx.editor, &BufferRegistry.remove_retired_buffer(&1, ctx.buffer))
    retired = editor_state(ctx)

    refute Ordered.waiting?(retired)

    assert :error ==
             MingaEditor.State.LSP.PendingRequests.fetch(retired.lsp.pending_requests, sel_ref)
  end

  defp start_lsp_editor(content, opts) do
    ctx = start_editor(content, opts)
    :ok = WorkspaceLsp.bind_editor(ctx.editor, @sync, @sync_table)
    ctx
  end

  defp start_retire_lifecycle_port(parent) do
    start_supervised!(
      {Task, fn -> retire_lifecycle_port_loop(parent) end},
      id: {:retire_lifecycle_port, make_ref()}
    )
  end

  defp retire_lifecycle_port_loop(parent) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:retire_lifecycle_attempt, command})
        GenServer.reply(from, :accepted)
        retire_lifecycle_port_loop(parent)
    end
  end

  defmodule AdmittingVersionClient do
    @moduledoc false
    use GenServer

    @impl true
    @spec init(pid()) :: {:ok, map()}
    def init(parent) do
      capabilities = %{
        "codeActionProvider" => true,
        "renameProvider" => true,
        "referencesProvider" => true,
        "documentFormattingProvider" => true,
        "selectionRangeProvider" => true
      }

      Minga.LSP.Client.Metadata.publish(capabilities, :utf16)
      {:ok, %{parent: parent, docs: %{}}}
    end

    @impl true
    @spec handle_call(term(), GenServer.from(), map()) :: {:reply, term(), map()}
    def handle_call(
          {:validate_document_version, uri, wire_version, buffer, rev, seq},
          _from,
          state
        ) do
      reply =
        case Map.fetch(state.docs, uri) do
          {:ok, doc} -> OpenDocument.validate(doc, wire_version, buffer, rev, seq)
          :error -> {:error, :not_open}
        end

      {:reply, reply, state}
    end

    def handle_call(_msg, _from, state), do: {:reply, :full, state}

    @impl true
    @spec handle_cast(term(), map()) :: {:noreply, map()}
    def handle_cast({:did_open, uri, _language_id, buffer, snapshot}, state) do
      doc = OpenDocument.open(uri, buffer, snapshot)
      docs = Map.put(state.docs, uri, doc)
      Minga.LSP.Client.Metadata.publish_open_documents(docs)
      {:noreply, %{state | docs: docs}}
    end

    def handle_cast({:did_change, uri, buffer, snapshot}, state) do
      docs =
        case Map.fetch(state.docs, uri) do
          {:ok, doc} ->
            case OpenDocument.full_change(doc, buffer, snapshot) do
              {:send, updated} -> Map.put(state.docs, uri, updated)
              :ignore -> state.docs
            end

          :error ->
            doc = OpenDocument.open(uri, buffer, snapshot)

            {:send, updated} =
              OpenDocument.full_change(%{doc | buffer_sequence: -1}, buffer, snapshot)

            Map.put(state.docs, uri, updated)
        end

      Minga.LSP.Client.Metadata.publish_open_documents(docs)
      {:noreply, %{state | docs: docs}}
    end

    def handle_cast(
          {:request_document_async, uri, buffer, snapshot, method, _params, caller, ref},
          state
        ) do
      doc =
        case Map.fetch(state.docs, uri) do
          {:ok, existing} ->
            case OpenDocument.full_change(existing, buffer, snapshot) do
              {:send, updated} -> updated
              :ignore -> %{existing | version: max(existing.version, 2)}
            end

          :error ->
            base = OpenDocument.open(uri, buffer, snapshot)
            %{base | version: 2}
        end

      docs = Map.put(state.docs, uri, doc)
      Minga.LSP.Client.Metadata.publish_open_documents(docs)

      baseline = %DocumentContext{
        client: self(),
        buffer: buffer,
        uri: uri,
        buffer_file_path: snapshot.file_path,
        buffer_revision: snapshot.version,
        buffer_sequence: snapshot.sequence,
        lsp_version: doc.version,
        encoding: :utf16,
        workspace_baselines: docs
      }

      send(caller, {:lsp_document_admitted, ref, baseline})
      send(state.parent, {:admitted_request, method, ref, caller, doc.version})
      {:noreply, %{state | docs: docs}}
    end

    def handle_cast({:async_request, "workspace/executeCommand", params, caller, ref}, state) do
      send(state.parent, {:executed_lsp_command, params["command"]})
      send(caller, {:lsp_response, ref, {:ok, nil}})
      {:noreply, state}
    end

    def handle_cast(_msg, state), do: {:noreply, state}
  end

  defmodule SuspendableClient do
    @moduledoc false
    use GenServer

    @impl true
    @spec init(pid()) :: {:ok, pid()}
    def init(parent) do
      capabilities = %{
        "codeLensProvider" => true,
        "inlayHintProvider" => true,
        "documentHighlightProvider" => true,
        "selectionRangeProvider" => true,
        "documentFormattingProvider" => true
      }

      Minga.LSP.Client.Metadata.publish(capabilities, :utf16)
      {:ok, parent}
    end

    @impl true
    @spec handle_call(term(), GenServer.from(), pid()) :: {:reply, :full, pid()}
    def handle_call(_msg, _from, parent), do: {:reply, :full, parent}

    @impl true
    @spec handle_cast(term(), pid()) :: {:noreply, pid()}
    def handle_cast(
          {:request_document_async, _uri, _buffer, snapshot, method, params, _caller, ref},
          parent
        ) do
      send(parent, {:lsp_event, {:request_document, method, params, snapshot, ref}})
      {:noreply, parent}
    end

    def handle_cast(_msg, parent), do: {:noreply, parent}
  end

  defp rename_text_edit do
    %{
      "range" => %{
        "start" => %{"line" => 0, "character" => 0},
        "end" => %{"line" => 0, "character" => 8}
      },
      "newText" => "new_name"
    }
  end

  defp deliver_workspace_reply(ctx, worker, ref, result) do
    monitor = Process.monitor(worker)
    send(worker, {:lsp_response, ref, result})
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    Call.state(ctx.editor)
  end

  defp deliver_client_response(ctx, client, ref, result) do
    caller = GenServer.call(client, {:deliver_response, ref, result})
    assert is_pid(caller)
    mref = Process.monitor(caller)
    assert_receive {:DOWN, ^mref, :process, ^caller, _reason}
    GenServer.call(ctx.editor, :api_mode)
  end

  defp start_test_client(parent) do
    client =
      start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             capabilities = %{
               "codeLensProvider" => true,
               "inlayHintProvider" => true,
               "documentHighlightProvider" => true,
               "selectionRangeProvider" => true,
               "documentFormattingProvider" => true
             }

             Minga.LSP.Client.Metadata.publish(capabilities, :utf16)
             send(parent, {:lsp_client_ready, self()})
             client_loop(parent, %{}, %{})
           end},
          id: make_ref()
        )
      )

    assert_receive {:lsp_client_ready, ^client}
    client
  end

  defp client_loop(parent, docs, workers) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{
          "codeLensProvider" => true,
          "inlayHintProvider" => true,
          "documentHighlightProvider" => true,
          "selectionRangeProvider" => true
        })

        client_loop(parent, docs, workers)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        client_loop(parent, docs, workers)

      {:"$gen_call", from, :status} ->
        GenServer.reply(from, :ready)
        client_loop(parent, docs, workers)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        client_loop(parent, docs, workers)

      {:"$gen_call", from, :ready_encoding} ->
        GenServer.reply(from, {:ok, :utf16})
        client_loop(parent, docs, workers)

      {:"$gen_call", from, {:deliver_response, ref, result}} ->
        {caller, workers} = Map.pop(workers, ref)
        if is_pid(caller), do: send(caller, {:lsp_response, ref, result})
        GenServer.reply(from, caller)
        client_loop(parent, docs, workers)

      {:"$gen_cast",
       {:request_document_async, uri, buffer, snapshot, method, params, caller, ref}} ->
        doc =
          case Map.fetch(docs, uri) do
            {:ok, existing} ->
              case OpenDocument.full_change(existing, buffer, snapshot) do
                {:send, updated} -> updated
                :ignore -> existing
              end

            :error ->
              OpenDocument.open(uri, buffer, snapshot)
          end

        docs = Map.put(docs, uri, doc)
        Metadata.publish_open_documents(docs)

        context = %DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: doc.version,
          encoding: :utf16,
          workspace_baselines: docs
        }

        send(caller, {:lsp_document_admitted, ref, context})
        send(parent, {:lsp_event, {:request_document, method, params, snapshot, ref}})
        client_loop(parent, docs, Map.put(workers, ref, caller))

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, params, _caller, ref}} ->
        doc = OpenDocument.open(uri, buffer, snapshot)
        docs = Map.put(docs, uri, doc)
        Metadata.publish_open_documents(docs)

        context = %DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: doc.version,
          encoding: :utf16
        }

        send(parent, {:lsp_event, {:request_document, method, params, snapshot, ref}})
        GenServer.reply(from, {:ok, ref, context})
        client_loop(parent, docs, workers)

      {:"$gen_call", from, {:validate_document_version, _uri, _wire, _buf, _rev, _seq}} ->
        GenServer.reply(from, :ok)
        client_loop(parent, docs, workers)

      {:"$gen_cast", {:did_change, uri, buffer, snapshot}} ->
        docs =
          case Map.fetch(docs, uri) do
            {:ok, existing} ->
              case OpenDocument.full_change(existing, buffer, snapshot) do
                {:send, updated} -> Map.put(docs, uri, updated)
                :ignore -> docs
              end

            :error ->
              Map.put(docs, uri, OpenDocument.open(uri, buffer, snapshot))
          end

        Metadata.publish_open_documents(docs)
        send(parent, {:lsp_event, {:did_change, snapshot.content}})
        client_loop(parent, docs, workers)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:lsp_event, {:cancel_request, ref}})
        client_loop(parent, docs, Map.delete(workers, ref))

      _other ->
        client_loop(parent, docs, workers)
    end
  end

  defp drain_lsp_events do
    receive do
      {:lsp_event, _} -> drain_lsp_events()
    after
      0 -> :ok
    end
  end
end
