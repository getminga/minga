defmodule MingaEditor.LspActions.LspKeyOrderTest do
  @moduledoc """
  Regression tests for ParserKeyOrder LSP properties: non-blocking foreground LSP waits,
  Ctrl-G wait cancellation, failed picker target retirement, SyncServer.request_document
  didChange fencing across all LSP action entry points, and {Buffer.version, ChangeLog.sequence}
  aliasing safety across undo/redo.
  """

  # async: false because fake clients register in the singleton SyncServer ETS table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.LspActions
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow

  @moduletag :tmp_dir
  @ctrl_g {?g, 0x02}

  test "foreground LSP wait is non-blocking, preserves causal key order, and cancels cleanly on Ctrl-G",
       %{tmp_dir: dir} do
    path = Path.join(dir, "nav.ex")
    File.write!(path, "alpha\nbeta\ngamma\n")
    ctx = start_editor("alpha\nbeta\ngamma\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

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

  test "failed find_references picker retires queued picker keys without leaking them as buffer edits",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "refs.ex")
    File.write!(path, "alpha\nbeta\n")
    ctx = start_editor("alpha\nbeta\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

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
    ctx = start_editor("v0\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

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
        Minga.LSP.SyncServer,
        {:minga_event, :buffer_changed,
         %Events.BufferChangedEvent{
           buffer: ctx.buffer,
           source: :user,
           sequence: seq,
           version: ver,
           delta: nil
         }}
      )

      Call.replace_state(ctx.editor, action_fn)

      assert_receive {:lsp_event, {:did_change, ^text}}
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
    ctx = start_editor("def foo, do: :ok\n", file_path: path, project_root: dir)
    parent = self()

    client = start_test_client(parent)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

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

    undo_event = %Events.BufferChangedEvent{
      buffer: ctx.buffer,
      source: :user,
      version: hover_ver,
      sequence: aliased_seq
    }

    assert {:dismissed, _dismissed} = CodeHoverWorkflow.source_edited(hover_state, undo_event)

    # Verify CodeHoverWorkflow.source_live? rejects nil-sequence or old-sequence sources on the same version.
    refute CodeHoverWorkflow.source_live?(hover_state, popup.code_source)
    fresh_hover = CodeHoverWorkflow.open_cursor(hover_state)
    fresh_popup = MingaEditor.Shell.Runtime.state(fresh_hover.shell_runtime).hover_popup
    assert CodeHoverWorkflow.source_live?(fresh_hover, fresh_popup.code_source)
    refute CodeHoverWorkflow.source_live?(fresh_hover, %{fresh_popup.code_source | sequence: 0})

    refute CodeHoverWorkflow.source_live?(
             fresh_hover,
             Map.delete(fresh_popup.code_source, :sequence)
           )
  end

  test "LspActions and CompletionHandling signatureHelp do not block Editor when SyncServer is suspended",
       %{tmp_dir: dir} do
    path = Path.join(dir, "non_blocking_lsp.ex")
    File.write!(path, "foo(\nbar\nbaz\n")
    ctx = start_editor("foo(\nbar\nbaz\n", file_path: path, project_root: dir)
    parent = self()
    client = start_test_client(parent)
    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    :sys.suspend(SyncServer)

    on_exit(fn ->
      try do
        :sys.resume(SyncServer)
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

    :sys.resume(SyncServer)

    assert_receive {:lsp_event, {:request_document, "textDocument/definition", _, _snap, nav_ref}}

    send(ctx.editor, {:lsp_response, nav_ref, {:ok, nil}})
    GenServer.call(ctx.editor, :api_mode)
    assert buffer_cursor(ctx) == {2, 0}

    # SignatureHelp also admits via SyncServer.request_document_async without blocking Editor.
    :sys.suspend(SyncServer)
    BufferProcess.move_to(ctx.buffer, {0, 4})

    Call.replace_state(ctx.editor, fn state ->
      state = %{
        state
        | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)
      }

      MingaEditor.CompletionHandling.maybe_handle(state, true, ?(, 0)
    end)

    assert is_atom(GenServer.call(ctx.editor, :api_mode))
    :sys.resume(SyncServer)

    assert_receive {:lsp_event,
                    {:request_document, "textDocument/signatureHelp", _, _snap, _sig_ref}}
  end

  test "code_action, rename, selection_range, formatting, and supports_capability? never block when SyncServer and Client are suspended",
       %{tmp_dir: dir} do
    path = Path.join(dir, "nonblocking.ex")
    File.write!(path, "alpha()\n")
    ctx = start_editor("alpha()\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.SuspendableClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    :sys.suspend(SyncServer)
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
      :sys.resume(SyncServer)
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

  test "retiring a buffer removes pending hover refs and cancels hover async workers", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "hover_retire.ex")
    File.write!(path, "alpha\n")
    ctx = start_editor("alpha\n", file_path: path, project_root: dir)
    parent = self()

    {:ok, client} = GenServer.start_link(__MODULE__.SuspendableClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    :sys.suspend(SyncServer)

    hover_ref =
      try do
        Call.replace_state(ctx.editor, &CodeHoverWorkflow.open_cursor/1)
        state = editor_state(ctx)
        popup = MingaEditor.Shell.Runtime.state(state.shell_runtime).hover_popup
        {ref, _sections} = popup.pending_code
        ref
      after
        :sys.resume(SyncServer)
      end

    assert {:ok, {:hover, ^client, buffer_pid}} =
             MingaEditor.State.LSP.PendingRequests.fetch(
               editor_state(ctx).lsp.pending_requests,
               hover_ref
             )

    assert buffer_pid == ctx.buffer
    worker = Map.fetch!(editor_state(ctx).lsp.async_workers, hover_ref)
    mon = Process.monitor(worker)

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

    assert_receive {:DOWN, ^mon, :process, ^worker, _reason}

    assert :error ==
             MingaEditor.State.LSP.PendingRequests.fetch(
               editor_state(ctx).lsp.pending_requests,
               hover_ref
             )

    refute Map.has_key?(editor_state(ctx).lsp.async_workers, hover_ref)
  end

  test "live MingaEditor forwards {:lsp_document_admitted, ref, context} so code_action, rename, and selection_range succeed after an edit (lsp_version >= 2)",
       %{tmp_dir: dir} do
    path = Path.join(dir, "admitted_live.ex")
    File.write!(path, "alpha\n")
    ctx = start_editor("alpha\n", file_path: path, project_root: dir)
    parent = self()
    uri = SyncServer.path_to_uri(path)

    {:ok, client} = GenServer.start_link(__MODULE__.AdmittingVersionClient, parent)
    on_exit(fn -> if Process.alive?(client), do: GenServer.stop(client) end)

    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    # First open/admit at version 1 so any subsequent edit advances wire version >= 2.
    send(ctx.editor, {:minga_input, {:key_press, ?i, 0}})
    Enum.each(~c"beta ", &send(ctx.editor, {:minga_input, {:key_press, &1, 0}}))
    send(ctx.editor, {:minga_input, {:key_press, 27, 0}})
    GenServer.call(ctx.editor, :api_mode)
    SyncServer.open_document(ctx.buffer)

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
          {:picker, %{picker_ui: %{picker: %{items: [%{label: "Fix it [quickfix]"}]}}}},
          MingaEditor.Shell.Runtime.state(s.shell_runtime).modal
        )
      end)

    assert {:picker, %{picker_ui: %{picker: %{items: [%{label: "Fix it [quickfix]"}]}}}} =
             MingaEditor.Shell.Runtime.state(state.shell_runtime).modal

    # Selecting the action validates DocumentContext wire version via Client.context_current?/1.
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
    assert state.lsp.selection_chain != nil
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
    def handle_cast({:did_open, uri, buffer, snapshot}, state) do
      doc = OpenDocument.open(uri, buffer, snapshot)
      {:noreply, %{state | docs: Map.put(state.docs, uri, doc)}}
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
             client_loop(parent, %{})
           end},
          id: make_ref()
        )
      )

    assert_receive {:lsp_client_ready, ^client}
    client
  end

  defp client_loop(parent, docs) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{
          "codeLensProvider" => true,
          "inlayHintProvider" => true,
          "documentHighlightProvider" => true,
          "selectionRangeProvider" => true
        })

        client_loop(parent, docs)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        client_loop(parent, docs)

      {:"$gen_call", from, :status} ->
        GenServer.reply(from, :ready)
        client_loop(parent, docs)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        client_loop(parent, docs)

      {:"$gen_call", from, :ready_encoding} ->
        GenServer.reply(from, {:ok, :utf16})
        client_loop(parent, docs)

      {:"$gen_cast",
       {:request_document_async, _uri, _buffer, snapshot, method, params, _caller, ref}} ->
        send(parent, {:lsp_event, {:request_document, method, params, snapshot, ref}})
        client_loop(parent, docs)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, method, params, _caller, ref}} ->
        doc = OpenDocument.open(uri, buffer, snapshot)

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
        client_loop(parent, Map.put(docs, uri, doc))

      {:"$gen_call", from, {:validate_document_version, _uri, _wire, _buf, _rev, _seq}} ->
        GenServer.reply(from, :ok)
        client_loop(parent, docs)

      {:"$gen_cast", {:did_change, _uri, _buf, snapshot}} ->
        send(parent, {:lsp_event, {:did_change, snapshot.content}})
        client_loop(parent, docs)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:lsp_event, {:cancel_request, ref}})
        client_loop(parent, docs)

      _other ->
        client_loop(parent, docs)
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
