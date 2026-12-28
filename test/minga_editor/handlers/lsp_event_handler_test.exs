defmodule MingaEditor.Handlers.LspEventHandlerTest do
  @moduledoc """
  Handler tests for `MingaEditor.Handlers.LspEventHandler`.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Editing.Completion
  alias Minga.Test.Call
  alias Minga.Test.CallCounter
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.Hover
  alias MingaEditor.Input.Router
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Renderer.{TextInteractionIndex, TextPresentation}
  alias MingaEditor.RenderModel.Window.{SourceOffsetMap, VisualRow}
  alias Minga.RenderModel.Window.Row
  alias MingaEditor.State.Render
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Registry.Snapshot
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.CodeHoverWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.LSP.FormatOperation
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Feedback
  alias MingaEditor.SignatureHelp
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Mouse
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.UI.Picker.CodeActionSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Test.FakeShell
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @sync __MODULE__.Sync
  @sync_table __MODULE__.Clients
  @events __MODULE__.Events

  setup_all do
    start_supervised!({Minga.Events, name: @events})
    start_supervised!({Registry, keys: :unique, name: __MODULE__.Buffers})
    start_supervised!({Minga.LSP.Supervisor, name: __MODULE__.LSP})
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: @events})

    start_supervised!(
      {Minga.LSP.SyncServer,
       name: @sync,
       table: @sync_table,
       events_registry: @events,
       buffer_registry: __MODULE__.Buffers,
       lsp_supervisor: __MODULE__.LSP,
       options_server: options}
    )

    :ok
  end

  describe "handle/2" do
    test "scheduled code lens and inlay hint refresh uses the active buffer" do
      {state, _inactive_path, active_path} = two_file_buffer_state()
      inactive_client = start_fake_lsp_client()
      active_client = start_fake_lsp_client()
      [inactive_buffer, active_buffer] = state.workspace.buffers.list
      register_lsp_client(inactive_buffer, inactive_client)
      register_lsp_client(active_buffer, active_client)

      assert {2, {new_state, effects}} =
               CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                 result = LspEventHandler.handle(state, :request_code_lens_and_inlay_hints)

                 # A request stops if its owner exits, so keep the traced caller alive through admission.
                 for _ <- 1..2 do
                   assert_receive {:lsp_document_admitted, _,
                                   %{buffer: ^active_buffer, client: ^active_client}}
                 end

                 result
               end)

      active_uri = Minga.LSP.SyncServer.path_to_uri(active_path)
      assert effects == []

      assert_receive {:lsp_request, "textDocument/codeLens",
                      %{"textDocument" => %{"uri" => ^active_uri}}, code_lens_caller,
                      code_lens_ref}

      assert_receive {:lsp_request, "textDocument/inlayHint",
                      %{
                        "textDocument" => %{"uri" => ^active_uri},
                        "range" => %{
                          "start" => %{"line" => request_top},
                          "end" => %{"line" => request_end}
                        }
                      }, inlay_hint_caller, inlay_hint_ref}

      assert is_pid(code_lens_caller)
      assert is_pid(inlay_hint_caller)
      snapshot = Minga.Buffer.file_sync_revision(active_buffer)
      request_rows = request_end - request_top
      assert {request_top, request_rows} == {7, 9}

      assert LSPState.fetch_pending_request(new_state.lsp, code_lens_ref) ==
               {:ok, {:response, :code_lens, active_client, active_buffer, snapshot, nil, nil}}

      assert LSPState.fetch_pending_request(new_state.lsp, inlay_hint_ref) ==
               {:ok,
                {:inlay_hint, active_client, active_buffer, snapshot, nil, request_top,
                 request_rows}}
    end

    test "documentHighlight and call hierarchy map bare CR and clamp interior CRLF under UTF-8" do
      content = "a\ré😀\r\ncat\n"
      state = file_buffer_state(content)
      buffer = state.workspace.buffers.active
      :ok = Minga.Buffer.move_to(buffer, {1, 0})
      register_lsp_client(buffer, start_fake_lsp_client(1, %{}, :utf16))

      _state = MingaEditor.LspActions.document_highlight(state)

      assert_receive {:lsp_request, "textDocument/documentHighlight",
                      %{"position" => %{"line" => 2, "character" => 0}}, _, _}

      _state = MingaEditor.LspActions.prepare_call_hierarchy(state)

      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy",
                      %{"position" => %{"line" => 2, "character" => 0}}, _, _}

      _state = MingaEditor.LspActions.prepare_outgoing_call_hierarchy(state)

      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy",
                      %{"position" => %{"line" => 2, "character" => 0}}, _, _}

      utf8_state = file_buffer_state(content)
      utf8_buffer = utf8_state.workspace.buffers.active
      :ok = Minga.Buffer.move_to(utf8_buffer, {0, 9})
      register_lsp_client(utf8_buffer, start_fake_lsp_client(1, %{}, :utf8))

      _state = MingaEditor.LspActions.document_highlight(utf8_state)

      assert_receive {:lsp_request, "textDocument/documentHighlight",
                      %{"position" => %{"line" => 1, "character" => 6}}, _, _}

      _state = MingaEditor.LspActions.prepare_call_hierarchy(utf8_state)

      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy",
                      %{"position" => %{"line" => 1, "character" => 6}}, _, _}

      _state = MingaEditor.LspActions.prepare_outgoing_call_hierarchy(utf8_state)

      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy",
                      %{"position" => %{"line" => 1, "character" => 6}}, _, _}
    end

    test "L08 producers capture current origin identity" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.document_highlight(state)
      assert_receive {:lsp_request, "textDocument/documentHighlight", _params, _caller, ref}

      assert {:ok,
              {:document_attempt, :document_highlight, _worker,
               {:positioned_response, :document_highlight, origin}}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert %{client: ^client, buffer: ^buffer, tab_id: nil, cursor: {0, 0}} = origin
      assert origin.identity == Buffer.file_sync_revision(buffer)

      state = MingaEditor.LspActions.code_lens(state)
      assert_receive {:lsp_request, "textDocument/codeLens", _params, _caller, ref}

      assert LSPState.fetch_pending_request(state.lsp, ref) ==
               {:ok,
                {:response, :code_lens, client, buffer, Minga.Buffer.file_sync_revision(buffer),
                 nil, nil}}

      state = MingaEditor.LspActions.inlay_hints(state)
      assert_receive {:lsp_request, "textDocument/inlayHint", params, _caller, ref}
      rows = params["range"]["end"]["line"] - params["range"]["start"]["line"]

      assert LSPState.fetch_pending_request(state.lsp, ref) ==
               {:ok,
                {:inlay_hint, client, buffer, Minga.Buffer.file_sync_revision(buffer), nil,
                 params["range"]["start"]["line"], rows}}
    end

    test "producer tracking ignores a response ref when origin buffer dies before version capture" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      new_state = MingaEditor.LspActions.workspace_symbols(state, "query")

      assert_receive {:lsp_request, "workspace/symbol", _params, _caller, ref}
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
    end

    test "L08 producer sends nothing when origin buffer dies before capture completes" do
      path = tmp_lsp_path("dead-code-lens")
      File.write!(path, "dead\n")
      on_exit(fn -> File.rm(path) end)
      buffer = buffer_that_dies_on_version(path)
      state = %{file_buffer_state("live\n") | workspace: workspace_for(buffer)}
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      assert {0, ^state} =
               CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                 MingaEditor.LspActions.code_lens(state)
               end)
    end

    test "L08 stale responses are taken once without touching presentation" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      ref = make_ref()

      lsp =
        state.lsp
        |> LSPState.track_response_request(
          ref,
          :code_lens,
          client,
          buffer,
          Minga.Buffer.file_sync_revision(buffer),
          nil,
          nil
        )
        |> LSPState.set_code_lenses([%{line: 0, title: "old"}])

      other =
        start_supervised!({BufferProcess, content: "other", events_registry: @events},
          id: {:buffer, make_ref()}
        )

      stale = %{
        state
        | workspace: %{state.workspace | buffers: %Buffers{active: other, list: [other]}},
          lsp: lsp
      }

      {result, effects} =
        LspEventHandler.handle(stale, {:lsp_response, ref, {:ok, [code_lens_response("new")]}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert result.lsp.code_lenses == [%{line: 0, title: "old"}]
    end

    test "inlay stale viewport top or rows is taken once without clearing hints" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      for {top, rows} <- [{1, 24}, {0, 25}] do
        ref = make_ref()

        lsp =
          state.lsp
          |> LSPState.track_inlay_hint_request(
            ref,
            client,
            buffer,
            Minga.Buffer.file_sync_revision(buffer),
            nil,
            top,
            rows
          )
          |> LSPState.set_inlay_hints([
            %{line: 0, col: 0, label: "old", padding_left: false, padding_right: false}
          ])

        {result, effects} =
          LspEventHandler.handle(
            %{state | lsp: lsp},
            {:lsp_response, ref, {:ok, [inlay_hint_response("new")]}}
          )

        assert effects == [:render_now]
        assert LSPState.fetch_pending_request(result.lsp, ref) == :error
        assert [%{label: "old"}] = result.lsp.inlay_hints
      end
    end

    test "correlated L08 error nil and invalid shapes apply retained or clearing semantics" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      snapshot = Minga.Buffer.file_sync_revision(buffer)
      code_error_ref = make_ref()
      code_nil_ref = make_ref()
      code_invalid_ref = make_ref()
      inlay_invalid_ref = make_ref()

      viewport =
        MingaEditor.Session.State.current_viewport(
          state.workspace,
          state.frontend.terminal_viewport
        )

      lsp =
        state.lsp
        |> LSPState.set_code_lenses([%{line: 0, title: "old"}])
        |> LSPState.set_inlay_hints([
          %{line: 0, col: 0, label: "old", padding_left: false, padding_right: false}
        ])
        |> LSPState.track_response_request(
          code_error_ref,
          :code_lens,
          client,
          buffer,
          snapshot,
          nil,
          nil
        )
        |> LSPState.track_response_request(
          code_nil_ref,
          :code_lens,
          client,
          buffer,
          snapshot,
          nil,
          nil
        )
        |> LSPState.track_response_request(
          code_invalid_ref,
          :code_lens,
          client,
          buffer,
          snapshot,
          nil,
          nil
        )
        |> LSPState.track_inlay_hint_request(
          inlay_invalid_ref,
          client,
          buffer,
          snapshot,
          nil,
          viewport.top,
          viewport.rows
        )

      {after_error, _effects} =
        LspEventHandler.handle(
          %{state | lsp: lsp},
          {:lsp_response, code_error_ref, {:error, "fail"}}
        )

      assert after_error.lsp.code_lenses == [%{line: 0, title: "old"}]

      {after_invalid_code, _effects} =
        LspEventHandler.handle(
          after_error,
          {:lsp_response, code_invalid_ref, {:ok, %{"bad" => true}}}
        )

      assert after_invalid_code.lsp.code_lenses == [%{line: 0, title: "old"}]

      {after_invalid_inlay, _effects} =
        LspEventHandler.handle(
          after_invalid_code,
          {:lsp_response, inlay_invalid_ref, {:ok, %{"bad" => true}}}
        )

      assert [%{label: "old"}] = after_invalid_inlay.lsp.inlay_hints

      {after_nil, _effects} =
        LspEventHandler.handle(after_invalid_inlay, {:lsp_response, code_nil_ref, {:ok, nil}})

      assert after_nil.lsp.code_lenses == []
    end

    test "unresolved code lens resolve inherits accepted initial origin" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      ref = make_ref()

      state = %{
        state
        | lsp:
            LSPState.track_response_request(
              state.lsp,
              ref,
              :code_lens,
              client,
              buffer,
              Minga.Buffer.file_sync_revision(buffer),
              nil,
              nil
            )
      }

      {result, _effects} =
        LspEventHandler.handle(
          state,
          {:lsp_response, ref, {:ok, [unresolved_code_lens_response()]}}
        )

      assert_receive {:lsp_request, "codeLens/resolve", _params, _caller, resolve_ref}

      assert LSPState.fetch_pending_request(result.lsp, resolve_ref) ==
               {:ok,
                {:response, :code_lens_resolve, client, buffer,
                 Minga.Buffer.file_sync_revision(buffer), nil, nil}}
    end

    test "references uses one structured identity from request through no-result response" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.find_references(state)

      assert_receive {:lsp_request, "textDocument/references", _params, caller, ref}
      assert is_pid(caller)

      assert %{id: operation_id, status: :running} =
               OperationFeedback.selected(state.feedback.operation_feedback)

      assert NoticeWorkflow.message(state) == nil

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(state.feedback.operation_feedback).message ==
               "No references found"
    end

    test "rename preserves newer edits in an open secondary target with an unversioned response" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.rename(state, "renamed")

      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      current = Minga.Buffer.content(target)
      revision = Minga.Buffer.sync_revision(target)

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      status = OperationFeedback.selected(result.feedback.operation_feedback)
      assert status.status == :error
      assert status.message =~ "target document changed"
      assert Minga.Buffer.content(target) == current
      assert current == "# pending review\n  active()\n"
      assert Minga.Buffer.sync_revision(target) == revision
    end

    test "rename does not use a newer local snapshot in place of an older synchronized target" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      observed = workspace_baselines([target])
      :ok = Minga.Buffer.insert_text(target, "# local change already made\n")
      client = start_fake_lsp_client(1, observed)
      register_lsp_client(origin, client)
      register_lsp_client(target, client)

      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(target) == "# local change already made\n  active()\n"
    end

    for {version, expected_status} <- [{nil, :success}, {1, :success}, {2, :error}] do
      test "rename honors an unchanged secondary TextDocumentEdit with version #{inspect(version)}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        client = start_fake_lsp_client(1, workspace_baselines([target]))
        register_lsp_client(origin, client)
        register_lsp_client(target, client)
        state = MingaEditor.LspActions.rename(state, "renamed")

        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
        state = flush_lsp_admitted(state, ref)
        version = unquote(version)
        expected_status = unquote(expected_status)
        uri = Minga.LSP.SyncServer.path_to_uri(target_path)

        edit = %{
          "documentChanges" => [
            %{
              "textDocument" => %{"uri" => uri, "version" => version},
              "edits" => [rename_target_edit()]
            }
          ]
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        feedback = OperationFeedback.selected(result.feedback.operation_feedback)
        assert feedback.status == expected_status

        case feedback.status do
          :success ->
            assert Minga.Buffer.content(target) == "  renamed()\n"
            Minga.Buffer.undo(target)
            assert Minga.Buffer.content(target) == "  active()\n"

          :error ->
            assert feedback.message =~ "version_mismatch"
            assert Minga.Buffer.content(target) == "  active()\n"
        end
      end
    end

    test "unversioned rename still applies to an unchanged locally observed secondary target" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client()
      register_lsp_client(origin, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :success
      assert Minga.Buffer.content(target) == "  renamed()\n"
      Minga.Buffer.undo(target)
      assert Minga.Buffer.content(target) == "  active()\n"
    end

    test "unversioned rename refuses a secondary file opened and edited after dispatch" do
      state = file_buffer_state("active()\n")
      target_path = tmp_lsp_path("opened-after-request")
      File.write!(target_path, "  active()\n")
      on_exit(fn -> File.rm(target_path) end)
      client = start_fake_lsp_client()
      register_lsp_client(state.workspace.buffers.active, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}

      target =
        start_supervised!(
          {BufferProcess,
           file_path: target_path, content: "  active()\n", events_registry: @events},
          id: {:buffer, make_ref()}
        )

      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      buffers = Buffers.add_background(state.workspace.buffers, target)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename keeps ordered partial application when an independent secondary target is stale" do
      {state, target_path, origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client()
      register_lsp_client(origin, client)

      # No synchronized record for this target: its local request-time identity must still protect it.
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")

      source_edit =
        put_in(rename_target_edit(), ["range"], %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        })

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{
              "uri" => Minga.LSP.SyncServer.path_to_uri(origin_path),
              "version" => nil
            },
            "edits" => [source_edit]
          },
          %{
            "textDocument" => %{
              "uri" => Minga.LSP.SyncServer.path_to_uri(target_path),
              "version" => nil
            },
            "edits" => [rename_target_edit()]
          }
        ]
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      feedback = OperationFeedback.selected(result.feedback.operation_feedback)
      assert feedback.status == :error
      assert feedback.message =~ "applied 1 edit across 1 of 2 files"
      assert feedback.message =~ "target document changed"
      assert Minga.Buffer.content(origin) == "renamed\n"
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename rejects a replacement target with identical text and counters" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)
      revision = Minga.Buffer.sync_revision(target)
      assert {:ok, ^target_path} = Minga.Buffer.close_if_clean(target)

      reopened =
        start_supervised!(
          {BufferProcess,
           file_path: target_path, content: "  active()\n", events_registry: @events},
          id: {:buffer, make_ref()}
        )

      assert Minga.Buffer.sync_revision(reopened) == revision
      buffers = Buffers.replace_list(state.workspace.buffers, [reopened, origin], 1)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

      edit = %{
        "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
      }

      {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :error
      assert Minga.Buffer.content(reopened) == "  active()\n"
    end

    for placement <- [:inactive_tab, :retained] do
      test "rename applies an unchanged unsynchronized secondary in #{placement}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        state = place_secondary_outside_active_tab(state, target, unquote(placement))
        client = start_fake_lsp_client()
        register_lsp_client(origin, client)
        state = MingaEditor.LspActions.rename(state, "renamed")
        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
        state = flush_lsp_admitted(state, ref)

        edit = %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        assert OperationFeedback.selected(result.feedback.operation_feedback).status == :success
        assert Minga.Buffer.content(target) == "  renamed()\n"
        Minga.Buffer.undo(target)
        assert Minga.Buffer.content(target) == "  active()\n"
      end

      test "rename does not reopen a retired unsynchronized secondary in #{placement}" do
        {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
        [target, origin] = state.workspace.buffers.list
        state = place_secondary_outside_active_tab(state, target, unquote(placement))
        client = start_fake_lsp_client()
        register_lsp_client(origin, client)
        state = MingaEditor.LspActions.rename(state, "renamed")
        assert_receive {:lsp_request, "textDocument/rename", _params, _caller, ref}
        state = flush_lsp_admitted(state, ref)

        :ok = Minga.Buffer.insert_text(target, "# pending review\n")
        assert :ok = Minga.Buffer.save(target)
        assert {:ok, ^target_path} = Minga.Buffer.close_if_clean(target)
        state = EditorState.remove_buffer(state, target)

        edit = %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        }

        {result, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

        feedback = OperationFeedback.selected(result.feedback.operation_feedback)
        assert feedback.status == :error
        assert feedback.message =~ "target document changed"
        assert Minga.Buffer.editable_file_owner(target_path) == :not_found
        assert File.read!(target_path) == "# pending review\n  active()\n"
        assert result.workspace.buffers.active == origin
      end
    end

    test "selecting a rename-like code action protects a secondary target edited during the picker" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)
      state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)

      action = %{
        "title" => "Rename call",
        "edit" => %{
          "changes" => %{Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]}
        },
        "command" => %{"command" => "test.must_not_run"}
      }

      {picker_state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert {:picker, %{picker_ui: %{picker: picker}}} = picker_state.shell_runtime.state.modal
      item = MingaEditor.UI.Picker.selected_item(picker)
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")
      result = CodeActionSource.on_select(item, picker_state)

      assert NoticeWorkflow.message(result) =~ "target document changed"
      assert_no_execute_command(client)
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "a deferred code action retains its initial secondary target revision through resolve" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)

      task_supervisor = start_supervised!({Task.Supervisor, []})

      scheduler =
        start_supervised!(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor, observer: self()}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      state = %{
        state
        | effect_scheduler: scheduler,
          frontend: %{state.frontend | rendering: :disabled}
      }

      state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)
      action = %{"title" => "Resolve rename", "data" => %{"id" => 1}}

      {picker_state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert {:picker, %{picker_ui: %{picker: picker}}} = picker_state.shell_runtime.state.modal

      state =
        CodeActionSource.on_select(MingaEditor.UI.Picker.selected_item(picker), picker_state)

      assert_receive {:lsp_request, "codeAction/resolve", ^action, worker, resolve_ref}
      :ok = Minga.Buffer.insert_text(target, "# pending review\n")

      resolved =
        Map.merge(action, %{
          "edit" => %{
            "changes" => %{
              Minga.LSP.SyncServer.path_to_uri(target_path) => [rename_target_edit()]
            }
          },
          "command" => %{"command" => "test.must_not_run"}
        })

      send(worker, {:lsp_response, resolve_ref, {:ok, resolved}})
      assert_receive {:effect_result, ^scheduler, %MingaEditor.Effect.Outcome{} = outcome}

      assert {:noreply, result} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert NoticeWorkflow.message(result) =~ "target document changed"
      assert_no_execute_command(client)
      assert Minga.Buffer.content(target) == "# pending review\n  active()\n"
    end

    test "rename uses one structured identity from request through no-result response" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      state = MingaEditor.LspActions.rename(state, "renamed")

      assert_receive {:lsp_request, "textDocument/rename", _params, caller, ref}
      assert is_pid(caller)
      state = flush_lsp_admitted(state, ref)

      assert {:ok, {:workspace_operation, :rename, operation_id, nil, context}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert context.client == client
      assert context.buffer == buffer

      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :running
      assert NoticeWorkflow.message(state) == nil

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
      assert OperationFeedback.selected(state.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(state.feedback.operation_feedback).message ==
               "Rename returned no edits"
    end

    test "code action picker rejects selection after the origin buffer changes" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)

      :ok = BufferProcess.insert_text(buffer, "!")

      action = %{
        "title" => "Run stale action",
        "command" => %{"command" => "test.stale"}
      }

      result = CodeActionSource.on_select(%Item{id: {0, action, context}, label: "stale"}, state)

      assert_no_execute_command(client)

      assert NoticeWorkflow.message(result) ==
               "Code action rejected because its source document changed"
    end

    test "code action picker suppresses follow-on command when its edit fails" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)

      action = %{
        "title" => "Invalid edit",
        "edit" => %{
          "changes" => %{
            context.uri => [
              %{
                "range" => %{
                  "start" => %{"line" => 99, "character" => 0},
                  "end" => %{"line" => 99, "character" => 1}
                },
                "newText" => "broken"
              }
            ]
          }
        },
        "command" => %{"command" => "test.must_not_run"}
      }

      result =
        CodeActionSource.on_select(%Item{id: {0, action, context}, label: "invalid"}, state)

      assert_no_execute_command(client)
      assert Minga.Buffer.content(buffer) == "hello\n"
      assert NoticeWorkflow.message(result) =~ "could not apply edits"
    end

    test "code action picker treats a present non-map edit as failure and suppresses its command" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      version = Minga.Buffer.version(buffer)
      state = MingaEditor.LspActions.code_action(state)

      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, ref}
      state = flush_lsp_admitted(state, ref)

      assert {:ok, {:workspace_response, :code_action, generation, context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      action = %{
        "title" => "Malformed edit",
        "edit" => "not-a-workspace-edit",
        "command" => %{"command" => "test.must_not_run"}
      }

      {picker_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action]}})

      assert effects == [:render_now]

      result =
        CodeActionSource.on_select(
          %Item{id: {0, action, context, generation}, label: "Malformed edit"},
          picker_state
        )

      assert_no_execute_command(client)
      assert Minga.Buffer.version(buffer) == version
      assert Minga.Buffer.content(buffer) == "hello\n"
      assert NoticeWorkflow.message(result) =~ "invalid workspace edit"
    end

    test "versioned empty workspace edit validates the producing client mapping" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client(1)
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      context = document_context(client, buffer)
      version = Minga.Buffer.version(buffer)
      dirty? = Minga.Buffer.dirty?(buffer)
      undo_source = BufferProcess.last_undo_source(buffer)

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{"uri" => context.uri, "version" => 2},
            "edits" => []
          }
        ]
      }

      assert {:error, result, message} =
               MingaEditor.LspActions.apply_workspace_edit_result(
                 state,
                 edit,
                 "Rename",
                 context
               )

      assert message =~ "version_mismatch"
      assert result == state
      assert Minga.Buffer.version(buffer) == version
      assert Minga.Buffer.dirty?(buffer) == dirty?
      assert BufferProcess.last_undo_source(buffer) == undo_source
    end

    test "reply handling for code action, rename, and versioned workspace edits never blocks while the client is stalled" do
      {state, target_path, _origin_path} = two_file_buffer_state("  active()\n")
      [target, origin] = state.workspace.buffers.list
      client = start_fake_lsp_client(1, workspace_baselines([target]))
      register_lsp_client(origin, client)
      register_lsp_client(target, client)

      state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, action_ref}
      state = flush_lsp_admitted(state, action_ref)

      state = MingaEditor.LspActions.rename(state, "renamed")
      assert_receive {:lsp_request, "textDocument/rename", _params, _caller, rename_ref}
      state = flush_lsp_admitted(state, rename_ref)

      uri = Minga.LSP.SyncServer.path_to_uri(target_path)
      context = document_context(client, origin)

      # Preload reply-path modules so lazy BEAM code loading does not affect the timing check.
      Enum.each(
        [
          LspEventHandler,
          MingaEditor.LspActions,
          MingaEditor.PickerUI,
          MingaEditor.UI.Picker.CodeActionSource
        ],
        &Code.ensure_loaded!/1
      )

      # Freeze the LSP client mailbox completely so any GenServer.call to it would deadlock/timeout.
      :sys.suspend(client)

      try do
        task =
          Task.async(fn ->
            {after_action, _} =
              LspEventHandler.handle(
                state,
                {:lsp_response, action_ref,
                 {:ok, [%{"title" => "Fix", "command" => %{"command" => "test.fix"}}]}}
              )

            {after_rename, _} =
              LspEventHandler.handle(
                after_action,
                {:lsp_response, rename_ref,
                 {:ok,
                  %{
                    "documentChanges" => [
                      %{
                        "textDocument" => %{"uri" => uri, "version" => 1},
                        "edits" => [rename_target_edit()]
                      }
                    ]
                  }}}
              )

            {after_action, after_rename,
             MingaEditor.LspActions.apply_workspace_edit_result(
               after_rename,
               %{
                 "documentChanges" => [
                   %{"textDocument" => %{"uri" => uri, "version" => 2}, "edits" => []}
                 ]
               },
               "Rename",
               context
             )}
          end)

        {after_action, _after_rename, edit_result} =
          case Task.yield(task, 2_000) do
            {:ok, result} ->
              result

            nil ->
              stack = Process.info(task.pid, :current_stacktrace)
              Task.shutdown(task, :brutal_kill)
              flunk("reply handling blocked while LSP client suspended: #{inspect(stack)}")
          end

        assert MingaEditor.Shell.Runtime.state(after_action.shell_runtime).modal != :none
        assert Minga.Buffer.content(target) == "  renamed()\n"
        assert {:error, _, _} = edit_result
      after
        if Process.alive?(client), do: :sys.resume(client)
      end
    end

    test "newer code-action request wins reverse-order responses and invalidates the old picker item" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)

      first_state = MingaEditor.LspActions.code_action(state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, first_ref}
      first_state = flush_lsp_admitted(first_state, first_ref)

      assert {:ok,
              {:workspace_response, :code_action, first_generation, first_context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(first_state.lsp, first_ref)

      second_state = MingaEditor.LspActions.code_action(first_state)
      assert_receive {:lsp_request, "textDocument/codeAction", _params, _caller, second_ref}
      second_state = flush_lsp_admitted(second_state, second_ref)
      assert LSPState.fetch_pending_request(second_state.lsp, first_ref) == :error

      assert {:ok,
              {:workspace_response, :code_action, second_generation, second_context, nil, {0, 0}}} =
               LSPState.fetch_pending_request(second_state.lsp, second_ref)

      action = %{
        "title" => "Current action",
        "command" => %{"command" => "test.current"}
      }

      {picker_state, _effects} =
        LspEventHandler.handle(second_state, {:lsp_response, second_ref, {:ok, [action]}})

      {unchanged, _effects} =
        LspEventHandler.handle(picker_state, {:lsp_response, first_ref, {:ok, [action]}})

      assert unchanged == picker_state
      assert second_generation > first_generation
      assert second_context.client == first_context.client

      stale_item = %Item{id: {0, action, first_context, first_generation}, label: "stale"}
      result = CodeActionSource.on_select(stale_item, unchanged)

      assert_no_execute_command(client)

      assert NoticeWorkflow.message(result) ==
               "Code action rejected because its source document changed"
    end

    test "references response terminalizes without recovery after the active workspace changes" do
      state = file_buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      state = MingaEditor.LspActions.find_references(state)

      assert_receive {:lsp_request, "textDocument/references", _params, _caller, ref}

      operation_id = OperationFeedback.selected(state.feedback.operation_feedback).id

      switched_state = %{state | workspace: base_state().workspace}
      {result, effects} = LspEventHandler.handle(switched_state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert OperationFeedback.selected(result.feedback.operation_feedback).id == operation_id
      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :stale

      assert OperationFeedback.selected(result.feedback.operation_feedback).message ==
               "References response ignored after source changed"

      assert NoticeWorkflow.message(result) == nil
    end

    test "a reference reply from a previous cursor or document revision cannot navigate or offer recovery" do
      for change <- [:cursor, :revision], empty? <- [true, false] do
        state = file_buffer_state("hello\nworld\n")
        client = start_fake_lsp_client()
        buffer = state.workspace.buffers.active
        register_lsp_client(buffer, client)
        state = MingaEditor.LspActions.find_references(state)
        assert_receive {:lsp_request, "textDocument/references", _, _, ref}

        case change do
          :cursor -> Minga.Buffer.move_to(buffer, {1, 0})
          :revision -> Minga.Buffer.insert_text(buffer, "changed ")
        end

        cursor = Minga.Buffer.cursor(buffer)

        reply =
          if empty?,
            do: [],
            else: [
              %{
                "uri" => Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer)),
                "range" => %{
                  "start" => %{"line" => 0, "character" => 0},
                  "end" => %{"line" => 0, "character" => 5}
                }
              }
            ]

        {result, [:render_now]} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, reply}})

        assert OperationFeedback.selected(result.feedback.operation_feedback).status == :stale
        assert NoticeWorkflow.message(result) == nil
        assert result.shell_runtime.state.modal == :none
        assert Minga.Buffer.cursor(buffer) == cursor
      end
    end

    test "references response for a different active tab terminalizes without domain effects" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      {operation_feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_references,
          "lsp:references:file.ex",
          "Finding references…",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
      }

      ref = make_ref()

      state = %{
        state
        | lsp:
            LSPState.track_navigation_request(
              state.lsp,
              ref,
              {:references, operation.id},
              document_context(client, buffer),
              999,
              Minga.Buffer.cursor(buffer),
              MingaEditor.Input.Ordered.focus_stamp(state)
            )
      }

      {result, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})
      selected = OperationFeedback.selected(result.feedback.operation_feedback)

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert selected.id == operation.id
      assert selected.status == :stale
      assert selected.message == "References response ignored after source changed"
      assert NoticeWorkflow.message(result) == nil
    end

    test "tracked current-origin response deletes pending ref and returns render_now" do
      state = file_buffer_state("origin\n")
      ref = make_ref()
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      state = track_definition(state, ref, document_context(client, buffer), nil, {0, 0})

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert effects == [:render_now]
    end

    test "an untracked definition reply cannot move the current source cursor" do
      state = file_buffer_state("origin\nline two\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)

      {result, _effects} =
        LspEventHandler.handle(
          state,
          {:lsp_response, make_ref(), {:ok, lsp_location(buffer, 1, 0)}}
        )

      assert result.workspace.buffers.active == buffer
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    test "definition response for no active buffer is taken and ignored without crashing" do
      state = file_buffer_state("origin\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state = track_definition(state, ref, document_context(client, buffer), nil, {0, 0})

      state = %{state | workspace: %{state.workspace | buffers: %Buffers{}}}

      {result, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(buffer, 1, 0)}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
      assert result.workspace.buffers.active == nil
      assert result.workspace.buffers.list == []
    end

    test "stale definition origins are taken without moving the current buffer" do
      state = file_buffer_state("origin\nline two\n")
      origin = state.workspace.buffers.active

      other =
        start_supervised!({BufferProcess, content: "other\nline two\n", events_registry: @events},
          id: {:buffer, make_ref()}
        )

      client = start_fake_lsp_client()
      other_client = start_fake_lsp_client()
      register_lsp_client(origin, client)
      context = document_context(client, origin)

      cases = [
        {:buffer,
         %{
           state
           | workspace: %{
               state.workspace
               | buffers: %Buffers{active: other, list: [origin, other], active_index: 1}
             }
         }, context, nil, {0, 0}},
        {:tab, state, context, 123, {0, 0}},
        {:client, state, %{context | client: other_client}, nil, {0, 0}},
        {:version, state, %{context | buffer_revision: context.buffer_revision + 1}, nil, {0, 0}},
        {:path, state, %{context | buffer_file_path: context.buffer_file_path <> ".old"}, nil,
         {0, 0}},
        {:cursor, state, context, nil, {1, 0}}
      ]

      for {stale_by, stale_state, captured_context, tab_id, cursor} <- cases do
        ref = make_ref()
        state = track_definition(stale_state, ref, captured_context, tab_id, cursor)

        {result, effects} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(origin, 1, 0)}})

        assert effects == [:render_now]
        assert LSPState.fetch_pending_request(result.lsp, ref) == :error

        assert Minga.Buffer.cursor(result.workspace.buffers.active) == {0, 0},
               "stale #{stale_by} moved the active buffer"
      end
    end

    test "dead origin buffer is stale during validation" do
      state = file_buffer_state("origin\nline two\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state = track_definition(state, ref, document_context(client, buffer), nil, {0, 0})

      response = {:ok, lsp_location(buffer, 1, 0)}
      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      {result, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(result.lsp, ref) == :error
    end

    test "accepted current-origin definition and document symbol responses still dispatch" do
      state = file_buffer_state("origin\nline two\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      ref = make_ref()

      state = track_definition(state, ref, document_context(client, buffer), nil, {0, 0})

      {state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, lsp_location(buffer, 1, 0)}})

      assert effects == [:render_now]
      assert Minga.Buffer.cursor(buffer) == {1, 0}
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error

      ref = make_ref()

      state =
        track_pending_request(
          state,
          ref,
          {:response, :document_symbol, client, buffer, Minga.Buffer.file_sync_revision(buffer),
           nil, nil}
        )

      {state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(state) == "No symbols found"
      assert LSPState.fetch_pending_request(state.lsp, ref) == :error
    end

    test "highlights decode a bare-CR row and UTF-16 columns against their producing document" do
      state = file_buffer_state("a\r😀origin\nwrong\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())
      :ok = Buffer.move_to(buffer, {0, 6})

      state = MingaEditor.LspActions.document_highlight(state)

      assert_receive {:lsp_request, "textDocument/documentHighlight",
                      %{"position" => %{"line" => 1, "character" => 2}}, _, ref}

      assert_receive {:fenced_lsp_request, ^ref, %{content: "a\r😀origin\nwrong\n"}}
      state = flush_lsp_admitted(state, ref)

      highlight = %{
        "range" => %{
          "start" => %{"line" => 1, "character" => 2},
          "end" => %{"line" => 1, "character" => 8}
        }
      }

      {result, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [highlight]}})

      identity = Buffer.file_sync_revision(buffer)

      assert {^buffer, ^identity, [%{start_line: 0, start_col: 6, end_line: 0, end_col: 12}]} =
               result.workspace.document_highlights
    end

    test "highlights and both kinds of call hierarchy preparation reject replies after edit and undo" do
      state = file_buffer_state("target\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())

      state = MingaEditor.LspActions.document_highlight(state)
      assert_receive {:lsp_request, "textDocument/documentHighlight", _, _, highlight_ref}
      assert_receive {:fenced_lsp_request, ^highlight_ref, _}
      state = flush_lsp_admitted(state, highlight_ref)

      state = MingaEditor.LspActions.prepare_call_hierarchy(state)
      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy", _, _, incoming_ref}
      assert_receive {:fenced_lsp_request, ^incoming_ref, _}
      state = flush_lsp_admitted(state, incoming_ref)

      state = MingaEditor.LspActions.prepare_outgoing_call_hierarchy(state)
      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy", _, _, outgoing_ref}
      assert_receive {:fenced_lsp_request, ^outgoing_ref, _}
      state = flush_lsp_admitted(state, outgoing_ref)

      restore_same_version(buffer)

      range = %{
        "start" => %{"line" => 0, "character" => 0},
        "end" => %{"line" => 0, "character" => 6}
      }

      {state, [:render_now]} =
        LspEventHandler.handle(
          state,
          {:lsp_response, highlight_ref, {:ok, [%{"range" => range}]}}
        )

      assert state.workspace.document_highlights == nil

      for ref <- [incoming_ref, outgoing_ref] do
        assert {0, {_state, [:render_now]}} =
                 CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                   LspEventHandler.handle(
                     state,
                     {:lsp_response, ref, {:ok, [%{"name" => "target"}]}}
                   )
                 end)
      end
    end

    for {prepare, direction, field} <- [
          {:prepare_call_hierarchy, "incomingCalls", "from"},
          {:prepare_outgoing_call_hierarchy, "outgoingCalls", "to"}
        ] do
      test "#{direction} replies retain the exact revision that produced their item" do
        state = file_buffer_state("target\n")
        buffer = state.workspace.buffers.active
        register_lsp_client(buffer, start_fake_lsp_client())
        uri = Minga.LSP.SyncServer.path_to_uri(Buffer.file_path(buffer))

        range = %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        }

        item = %{
          "name" => "target",
          "kind" => 12,
          "uri" => uri <> "-other",
          "range" => range,
          "selectionRange" => range
        }

        state = apply(MingaEditor.LspActions, unquote(prepare), [state])
        assert_receive {:lsp_request, "textDocument/prepareCallHierarchy", _, _, prepared_ref}
        state = flush_lsp_admitted(state, prepared_ref)

        {state, [:render_now]} =
          LspEventHandler.handle(state, {:lsp_response, prepared_ref, {:ok, [item]}})

        method = "callHierarchy/" <> unquote(direction)
        assert_receive {:lsp_request, ^method, %{"item" => ^item}, worker, calls_ref}
        assert_receive {:fenced_lsp_request, ^calls_ref, %{content: "target\n"}}
        state = flush_lsp_admitted(state, calls_ref)
        restore_same_version(buffer)
        send(worker, {:lsp_response, calls_ref, {:ok, [%{unquote(field) => item}]}})
        assert_receive {:lsp_response, ^calls_ref, _} = reply

        {state, [:render_now]} =
          LspEventHandler.handle(state, reply)

        assert Runtime.state(state.shell_runtime).modal == :none
      end
    end

    test "hover, highlight and both hierarchy stages leave the Editor free while SyncServer is held" do
      state = file_buffer_state("target\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())
      sync = Process.whereis(@sync)

      :ok = :sys.suspend(sync)

      {state, hover_ref, highlight_ref, prepare_ref} =
        try do
          state =
            state
            |> CodeHoverWorkflow.open_cursor()
            |> MingaEditor.LspActions.document_highlight()
            |> MingaEditor.LspActions.prepare_call_hierarchy()

          assert %{pending_code: {hover_ref, _}} = Runtime.state(state.shell_runtime).hover_popup
          attempts = state.lsp.pending_requests.document_attempts
          assert %{document_highlight: highlight_ref, call_hierarchy: prepare_ref} = attempts
          {state, hover_ref, highlight_ref, prepare_ref}
        after
          :ok = :sys.resume(sync)
        end

      assert_receive {:lsp_request, "textDocument/hover", _, _, ^hover_ref}
      assert_receive {:lsp_request, "textDocument/documentHighlight", _, _, ^highlight_ref}

      assert_receive {:lsp_request, "textDocument/prepareCallHierarchy", _, prepare_worker,
                      ^prepare_ref}

      uri = Minga.LSP.SyncServer.path_to_uri(Buffer.file_path(buffer))
      item = %{"uri" => uri, "name" => "target"}
      send(prepare_worker, {:lsp_response, prepare_ref, {:ok, [item]}})
      assert_receive {:lsp_response, ^prepare_ref, _} = prepared
      state = flush_lsp_admitted(state, prepare_ref)

      :ok = :sys.suspend(sync)

      calls_ref =
        try do
          {next, [:render_now]} = LspEventHandler.handle(state, prepared)
          assert %{call_hierarchy: calls_ref} = next.lsp.pending_requests.document_attempts
          assert calls_ref != prepare_ref
          calls_ref
        after
          :ok = :sys.resume(sync)
        end

      assert_receive {:lsp_request, "callHierarchy/incomingCalls", %{"item" => ^item}, _,
                      ^calls_ref}

      assert_receive {:fenced_lsp_request, ^calls_ref, %{content: "target\n"}}
    end

    test "second K focuses while the same request is still pending" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      cursor = Minga.Buffer.cursor(buffer)

      assert {1, {:handled, focused}} =
               CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                 result = state |> CodeHoverWorkflow.open_cursor() |> Hover.handle_key(?K, 0)
                 assert_receive {:lsp_document_admitted, _, %{buffer: ^buffer, client: ^client}}
                 result
               end)

      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      response = {:ok, %{"contents" => %{"kind" => "markdown", "value" => "**Current docs**"}}}
      {updated, [:render_now]} = LspEventHandler.handle(focused, {:lsp_response, ref, response})

      assert %HoverPopup{focused: true} = popup = Runtime.state(updated.shell_runtime).hover_popup
      assert HoverPopup.copy_text(popup) == "Current docs"
      assert Minga.Buffer.cursor(buffer) == cursor
    end

    test "same-version edit+undo aliasing rejects stale code lens, inlay hint, document highlight, document symbols, prepare rename, and code hover" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      client = start_fake_lsp_client()
      register_lsp_client(buffer, client)
      assert {_, 0, 0} = Minga.Buffer.file_sync_revision(buffer)

      state =
        state
        |> MingaEditor.LspActions.code_lens()
        |> MingaEditor.LspActions.inlay_hints()
        |> MingaEditor.LspActions.document_highlight()
        |> MingaEditor.LspActions.document_symbols()
        |> MingaEditor.LspActions.prepare_rename()
        |> CodeHoverWorkflow.open_cursor()

      assert_receive {:lsp_request, "textDocument/codeLens", _, _, code_lens_ref}
      assert_receive {:lsp_request, "textDocument/inlayHint", _, _, inlay_ref}
      assert_receive {:lsp_request, "textDocument/documentHighlight", _, _, highlight_ref}
      assert_receive {:lsp_request, "textDocument/documentSymbol", _, _, symbol_ref}
      assert_receive {:lsp_request, "textDocument/prepareRename", _, _, rename_ref}
      assert_receive {:lsp_request, "textDocument/hover", _, _, hover_ref}
      state = flush_lsp_admitted(state, highlight_ref)

      # Edit and undo so version returns to 0 while ChangeLog.sequence advances from 0 to 2.
      :ok = BufferProcess.insert_text(buffer, "x")
      :ok = BufferProcess.undo(buffer)
      :ok = BufferProcess.move_to(buffer, {0, 0})
      assert Minga.Buffer.version(buffer) == 0
      assert {_, 0, 2} = Minga.Buffer.file_sync_revision(buffer)

      state = %{
        state
        | lsp:
            state.lsp
            |> LSPState.set_code_lenses([%{line: 0, title: "current"}])
            |> LSPState.set_inlay_hints([
              %{line: 0, col: 0, label: "current", padding_left: false, padding_right: false}
            ])
      }

      {s1, _} =
        LspEventHandler.handle(
          state,
          {:lsp_response, code_lens_ref, {:ok, [code_lens_response("stale")]}}
        )

      assert s1.lsp.code_lenses == [%{line: 0, title: "current"}]

      {s2, _} =
        LspEventHandler.handle(
          s1,
          {:lsp_response, inlay_ref, {:ok, [inlay_hint_response("stale")]}}
        )

      assert [%{label: "current"}] = s2.lsp.inlay_hints

      highlight = %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        },
        "kind" => 1
      }

      {s3, _} = LspEventHandler.handle(s2, {:lsp_response, highlight_ref, {:ok, [highlight]}})
      assert s3.workspace.document_highlights == nil

      {s4, _} = LspEventHandler.handle(s3, {:lsp_response, symbol_ref, {:ok, []}})
      assert NoticeWorkflow.message(s4) == nil

      {s5, _} =
        LspEventHandler.handle(
          s4,
          {:lsp_response, rename_ref,
           {:ok,
            %{
              "start" => %{"line" => 0, "character" => 0},
              "end" => %{"line" => 0, "character" => 5}
            }}}
        )

      assert Minga.Editing.mode(s5) == :normal

      hover_ok = {:ok, %{"contents" => %{"kind" => "markdown", "value" => "**Stale docs**"}}}
      {s6, _} = LspEventHandler.handle(s5, {:lsp_response, hover_ref, hover_ok})
      popup = Runtime.state(s6.shell_runtime).hover_popup
      refute popup != nil and String.contains?(HoverPopup.copy_text(popup), "Stale docs")
    end

    test "diagnostic hover names the actual severity and source with the theme's roles" do
      alias Minga.Core.Face
      alias MingaEditor.State.Appearance
      alias MingaEditor.UI.Theme

      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))
      on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)

      for {severity, word, role, source} <- [
            {:error, "Error", :failure, "Expert"},
            {:warning, "Warning", :warning, "Credo"},
            {:info, "Info", :info, "ElixirLS"},
            {:hint, "Hint", :info, nil},
            {:warning, "Warning", :warning, ""}
          ] do
        Minga.Diagnostics.publish(:hover_test, uri, [
          %Minga.Diagnostics.Diagnostic{
            message: "First line\nSecond line",
            severity: severity,
            source: source,
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
          }
        ])

        Call.state(Minga.Diagnostics)

        for theme_name <- [:catppuccin_frappe, :astrodark, :catppuccin_latte] do
          theme = Theme.get!(theme_name)
          themed = %{state | appearance: Appearance.select_theme(state.appearance, theme)}
          opened = CodeHoverWorkflow.open_cursor(themed)
          popup = Runtime.state(opened.shell_runtime).hover_popup

          assert [
                   {heading, :text},
                   {[{"First line", :plain}], :text},
                   {[{"Second line", :plain}], :text}
                 ] =
                   HoverPopup.display_lines(popup)

          assert [{label, {:syntax, %Face{fg: color, bold: true}}} | checker] = heading
          assert label == "▌ #{word}"
          assert color == Theme.role_color(theme, role)

          if source in [nil, ""] do
            assert checker == []
          else
            assert [{" · " <> ^source, {:syntax, %Face{fg: muted}}}] = checker
            assert muted == Theme.role_color(theme, :text_muted)
          end
        end
      end
    end

    test "a diagnostic stays above the signature and first paragraph; focus adds the full docs" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))

      Minga.Diagnostics.publish(:hover_test, uri, [
        %Minga.Diagnostics.Diagnostic{
          message: "Unknown call",
          severity: :warning,
          range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
        }
      ])

      on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
      Call.state(Minga.Diagnostics)

      local_only = CodeHoverWorkflow.open_cursor(state)

      assert HoverPopup.copy_text(Runtime.state(local_only.shell_runtime).hover_popup) ==
               "▌ Warning\nUnknown call"

      register_lsp_client(buffer, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      markdown = "```elixir\nhello(name)\n```\n\nFirst paragraph.\n\nThe rest of the docs."
      message = {:lsp_response, ref, {:ok, %{"contents" => markdown}}}
      {state, [:render_now]} = LspEventHandler.handle(state, message)

      lines = fn state ->
        state.shell_runtime
        |> Runtime.state()
        |> Map.fetch!(:hover_popup)
        |> HoverPopup.display_lines()
        |> Enum.map(fn {segments, _type} -> Enum.map_join(segments, "", &elem(&1, 0)) end)
      end

      preview = lines.(state)
      assert ["▌ Warning", "Unknown call" | _] = preview
      assert signature = Enum.find_index(preview, &(&1 == "hello(name)"))
      assert paragraph = Enum.find_index(preview, &(&1 == "First paragraph."))
      assert signature < paragraph
      refute "The rest of the docs." in preview

      assert {:handled, focused} = Hover.handle_key(state, ?K, 0)
      assert "The rest of the docs." in lines.(focused)

      %{offer_id: first_offer} = Runtime.state(state.shell_runtime).hover_popup
      replacement = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      markdown = "Another first paragraph.\n\nOnly the replacement's full document."

      {replacement, [:render_now]} =
        LspEventHandler.handle(
          replacement,
          {:lsp_response, ref, {:ok, %{"contents" => markdown}}}
        )

      %{offer_id: replacement_offer} = Runtime.state(replacement.shell_runtime).hover_popup
      assert lines.(replacement) == ["▌ Warning", "Unknown call", "", "Another first paragraph."]

      stale_click = focus_hover_offer(replacement, first_offer)
      assert lines.(stale_click) == lines.(replacement)

      current_click = focus_hover_offer(stale_click, replacement_offer)
      assert "Only the replacement's full document." in lines.(current_click)
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    test "focused copy and close are scoped to the offered document and keep the caret" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      Minga.Buffer.set_option(buffer, :clipboard, :none)
      register_lsp_client(buffer, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      markdown = "First paragraph.\n\n[Local guide](http://localhost:8080/guide)"

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => markdown}}})

      assert {:handled, focused} = Hover.handle_key(state, ?K, 0)
      popup = Runtime.state(focused.shell_runtime).hover_popup
      offer = popup.offer_id
      copied = GuiActionHandler.dispatch(focused, {:surface_action, 128, offer, "copy", 0})
      assert {:handled, keyboard_copy} = Hover.handle_key(focused, ?y, 0)
      assert MingaEditor.Editing.registers(copied) == MingaEditor.Editing.registers(keyboard_copy)

      assert MingaEditor.State.Registers.get(MingaEditor.Editing.registers(copied), "") ==
               {"First paragraph.\n\nLocal guide", :charwise}

      replacement = CodeHoverWorkflow.open_cursor(copied)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {replacement, [:render_now]} =
        LspEventHandler.handle(
          replacement,
          {:lsp_response, ref, {:ok, %{"contents" => "Second doc"}}}
        )

      assert {:handled, replacement} = Hover.handle_key(replacement, ?K, 0)

      assert GuiActionHandler.dispatch(replacement, {:surface_action, 128, offer, "copy", 0}) ==
               replacement

      assert GuiActionHandler.dispatch(replacement, {:surface_action, 128, offer, "close", 0}) ==
               replacement

      popup = Runtime.state(replacement.shell_runtime).hover_popup
      current_offer = popup.offer_id
      assert current_offer != offer

      :ok = Minga.Buffer.insert_text(buffer, "changed ")
      caret = Minga.Buffer.cursor(buffer)
      refute CodeHoverWorkflow.source_live?(replacement, popup.code_source)

      assert GuiActionHandler.dispatch(replacement, {:surface_action, 128, offer, "close", 0}) ==
               replacement

      assert {:handled, keyboard_closed} = Hover.handle_key(replacement, ?q, 0)

      closed =
        GuiActionHandler.dispatch(replacement, {:surface_action, 128, current_offer, "close", 0})

      assert closed == keyboard_closed
      assert Runtime.state(closed.shell_runtime).hover_popup == nil
      assert Minga.Buffer.cursor(buffer) == caret
    end

    test "a disconnected or replaced provider cannot discard focused local diagnostics or add stale docs" do
      for {client_change, response} <- [
            {:removed, {:error, :connection_closed}},
            {:replaced, {:ok, %{"contents" => "Stale docs"}}}
          ] do
        state = file_buffer_state("hello\n")
        buffer = state.workspace.buffers.active
        uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))
        client = start_fake_lsp_client()
        register_lsp_client(buffer, client)

        Minga.Diagnostics.publish(:hover_test, uri, [
          %Minga.Diagnostics.Diagnostic{
            message: "Still here",
            severity: :warning,
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
          }
        ])

        on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
        Call.state(Minga.Diagnostics)

        assert {:handled, focused} =
                 state |> CodeHoverWorkflow.open_cursor() |> Hover.handle_key(?K, 0)

        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
        clients = if client_change == :removed, do: [], else: [start_fake_lsp_client(), client]
        Minga.LSP.SyncServer.put_clients(buffer, clients, @sync_table)

        {updated, [:render_now]} = LspEventHandler.handle(focused, {:lsp_response, ref, response})

        assert %HoverPopup{focused: true, pending_code: nil, code_range: {{0, 0}, {0, 1}}} =
                 popup = Runtime.state(updated.shell_runtime).hover_popup

        assert HoverPopup.copy_text(popup) == "▌ Warning\nStill here"
        assert Minga.Buffer.cursor(buffer) == {0, 0}
      end
    end

    test "attribution uses the editing task and remains last when LSP documentation arrives" do
      state = file_buffer_state("old\n")
      buffer = state.workspace.buffers.active
      source = Minga.Buffer.EditSource.minga("writer", "tool-42")
      version = Minga.Buffer.version(buffer)

      assert {:ok, _} =
               Minga.Buffer.replace_byte_range_if_version(
                 buffer,
                 version,
                 {0, 0},
                 3,
                 "NEW",
                 source
               )

      assert :ok = Minga.Buffer.move_to(buffer, {0, 0})

      state = CodeHoverWorkflow.open_cursor(state)
      popup = Runtime.state(state.shell_runtime).hover_popup
      assert {:open_session, "writer", "tool-42"} = popup.open_action
      assert HoverPopup.copy_text(popup) =~ "Minga · Agent writer\nUnreviewed · "
      assert HoverPopup.copy_text(popup) =~ "Change 1 of 1 in file · 1 line written"

      assert {:ok, target, {:minga, "writer"}, 1} =
               Minga.Buffer.prepare_review(buffer, {:cursor, 1})

      assert popup.code_source.review_offer == target
      assert focus_hover_offer(state, popup.offer_id) == state

      register_lsp_client(buffer, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Docs first."}}})

      popup = Runtime.state(state.shell_runtime).hover_popup
      assert {:open_session, "writer", "tool-42"} = popup.open_action
      assert HoverPopup.copy_text(popup) =~ "Docs first.\n\nMinga · Agent writer\nUnreviewed · "
      assert HoverPopup.copy_text(popup) =~ "Change 1 of 1 in file · 1 line written"
      assert focus_hover_offer(state, popup.offer_id) == state
      assert Minga.Buffer.cursor(buffer) == {0, 0}

      assert :ok = Minga.Buffer.decide_review(buffer, target, :keep)
      refute CodeHoverWorkflow.source_live?(state, popup.code_source)

      state = CodeHoverWorkflow.open_cursor(state)
      kept = Runtime.state(state.shell_runtime).hover_popup
      assert HoverPopup.copy_text(kept) =~ "Kept · "
      assert HoverPopup.copy_text(kept) =~ "Change extent and position unknown"
      refute HoverPopup.copy_text(kept) =~ "Change 1 of 1"
      assert kept.open_action == {:open_session, "writer", "tool-42"}
    end

    defp focus_hover_offer(state, offer) do
      {:ok, action} =
        ProtocolGUI.decode_gui_action(
          Minga.Protocol.Opcodes.gui_action_surface_action(),
          <<128::8, offer::64, 5::8, "focus", 0::64>>
        )

      GuiActionHandler.dispatch(state, action)
    end

    test "undo closes the displayed hover; a delayed event for its own sequence does not" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      :ok = Buffer.insert_text(buffer, "!")
      {revision, sequence} = Buffer.sync_revision(buffer)
      register_lsp_client(buffer, start_fake_lsp_client())

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Hello docs"}}})

      event = %Minga.Events.BufferChangedEvent{
        buffer: buffer,
        source: :user,
        sequence: sequence,
        version: revision
      }

      assert {state, []} = FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})
      assert HoverPopup.copy_text(Runtime.state(state.shell_runtime).hover_popup) == "Hello docs"

      :ok = Buffer.undo(buffer)
      {restored, newer_sequence} = Buffer.sync_revision(buffer)
      assert restored < revision
      event = %{event | version: restored, sequence: newer_sequence}

      assert {state, [{:render, 16}]} =
               FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
    end

    test "scrolling its source pane invalidates a code hover and refuses pending documentation" do
      state = file_buffer_state("one\ntwo\nthree\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      assert [{[{"Loading hover…", :plain}], :text}] =
               HoverPopup.display_lines(Runtime.state(state.shell_runtime).hover_popup)

      window = SessionState.active_window_struct(state.workspace)
      viewport = MingaEditor.Viewport.put_top(window.viewport, 1)

      windows =
        Windows.replace_window(
          state.workspace.windows,
          window.id,
          Window.set_viewport(window, viewport)
        )

      workspace = SessionState.set_windows(state.workspace, windows)
      scrolled = %{state | workspace: workspace}

      assert Runtime.state(CodeHoverWorkflow.reconcile_source(state).shell_runtime).hover_popup
      cleared = CodeHoverWorkflow.reconcile_source(scrolled)
      assert Runtime.state(cleared.shell_runtime).hover_popup == nil
      assert Minga.Buffer.cursor(buffer) == {0, 0}

      {next, [:render_now]} =
        LspEventHandler.handle(scrolled, {:lsp_response, ref, {:ok, %{"contents" => "Stale"}}})

      assert Runtime.state(next.shell_runtime).hover_popup == nil
    end

    test "older replies cannot replace a newer hover for the same source position" do
      state = file_buffer_state("hello\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, older}

      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, newer}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, newer, {:ok, %{"contents" => "New"}}})

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, older, {:ok, %{"contents" => "Old"}}})

      assert HoverPopup.copy_text(Runtime.state(state.shell_runtime).hover_popup) == "New"
    end

    test "hover uses only exact LSP ranges on the captured source revision" do
      state = file_buffer_state("🙂token rest\n")
      buffer = state.workspace.buffers.active
      assert :ok = Minga.Buffer.move_to(buffer, {0, 4})
      register_lsp_client(buffer, start_fake_lsp_client())

      for {start, expected} <- [{2, {{0, 4}, {0, 9}}}, {1, {{0, 4}, {0, 5}}}] do
        state = CodeHoverWorkflow.open_cursor(state)
        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

        response = %{
          "contents" => "Documentation",
          "range" => %{
            "start" => %{"line" => 0, "character" => start},
            "end" => %{"line" => 0, "character" => 7}
          }
        }

        {state, [:render_now]} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, response}})

        assert %{code_range: ^expected} = Runtime.state(state.shell_runtime).hover_popup
      end
    end

    test "pointer movement before a reply discards the pending popup" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = open_current_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      state = move_hover_pointer(state, {3, 20})
      assert Runtime.state(state.shell_runtime).hover_popup == nil

      message = {:lsp_response, ref, {:ok, %{"contents" => "Late docs"}}}
      {state, [:render_now]} = LspEventHandler.handle(state, message)
      assert Runtime.state(state.shell_runtime).hover_popup == nil
    end

    @tag native_hover_local_content: false
    test "a new native hit in the same cell rejects an undrawn dwell and reply", ctx do
      assert_same_cell_hover_replacement(ctx)
    end

    @tag native_hover_local_content: true
    test "a new native hit in the same cell replaces visible local hover before its reply", ctx do
      assert_same_cell_hover_replacement(ctx)
    end

    defp assert_same_cell_hover_replacement(%{native_hover_local_content: local?}) do
      state = file_buffer_state("alpha beta\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())

      if local? do
        uri = Minga.LSP.SyncServer.path_to_uri(Buffer.file_path(buffer))

        Minga.Diagnostics.publish(:hover_test, uri, [
          %Minga.Diagnostics.Diagnostic{
            message: "Only alpha",
            severity: :warning,
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5}
          }
        ])

        on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
        Call.state(Minga.Diagnostics)
      end

      state = point_at(state, 0, 1)
      event = Mouse.hover_sample(state.workspace.mouse)
      {row, col} = event.anchor
      original = CodeHoverWorkflow.pointer_observation(state, row, col, event)
      state = CodeHoverWorkflow.open_pointer(state, original)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 0, "character" => 1}}, _, old_ref}

      popup = Runtime.state(state.shell_runtime).hover_popup

      if local?,
        do: assert(HoverPopup.copy_text(popup) =~ "Only alpha"),
        else: assert(popup == nil)

      moved = %TextEvent{event | utf16_offset: 7}

      assert {:ok, target} =
               TextInteractionIndex.Reader.resolve_character(
                 state.render.text_interaction_reader,
                 moved
               )

      state = MingaEditor.Mouse.handle_text_event(state, moved, target)

      response = {:lsp_response, old_ref, {:ok, %{"contents" => "Old docs"}}}
      {state, [:render_now]} = LspEventHandler.handle(state, response)

      assert Runtime.state(state.shell_runtime).hover_popup == nil

      state = CodeHoverWorkflow.open_pointer(state, original)
      assert Runtime.state(state.shell_runtime).pending_hover == nil

      state = open_current_pointer(state)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 0, "character" => 7}}, _, new_ref}

      response = {:lsp_response, new_ref, {:ok, %{"contents" => "New docs"}}}
      {state, [:render_now]} = LspEventHandler.handle(state, response)

      assert HoverPopup.copy_text(Runtime.state(state.shell_runtime).hover_popup) == "New docs"
    end

    test "visible pointer hover survives the approach cell but dismisses on travel away" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = open_current_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Near"}}})

      assert %{anchor_row: row, anchor_col: col} = Runtime.state(state.shell_runtime).hover_popup

      near = move_hover_pointer(state, {row + 1, col + 1})
      assert HoverPopup.copy_text(Runtime.state(near.shell_runtime).hover_popup) == "Near"

      away = move_hover_pointer(near, {row + 1, col + 2})
      assert Runtime.state(away.shell_runtime).hover_popup == nil
    end

    test "a dwell resolves its displayed lease only while the captured pane has not scrolled" do
      state = file_buffer_state("one\ntarget\nthree\n")
      buffer = state.workspace.buffers.active
      window_id = state.workspace.windows.active
      register_lsp_client(buffer, start_fake_lsp_client())

      row = %Row{
        row_id: 7,
        row_type: :normal,
        buf_line: 1,
        text: "target",
        spans: [],
        content_hash: Row.compute_hash("target", [])
      }

      offset_map = SourceOffsetMap.new("target", "target", Minga.Core.Decorations.new(), 1)
      visual = VisualRow.new(row, offset_map, 0, 6, 0)
      {version, sequence} = Minga.Buffer.sync_revision(buffer)

      presentation =
        TextPresentation.new(
          window_id,
          buffer,
          version,
          :displayed,
          {:windowed, {visual}},
          91,
          sequence
        )

      index = TextInteractionIndex.new() |> TextInteractionIndex.publish(presentation)
      assert :ok = TextInteractionIndex.activate(index, window_id, 91)
      render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))

      event =
        TextEvent.new(%{
          window_id: window_id,
          presentation_id: 91,
          row_index: 0,
          row_id: 7,
          utf16_offset: 2,
          button: :none,
          event_type: :motion,
          mods: 0,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0,
          anchor: {0, 0}
        })

      target =
        MingaEditor.Mouse.Target.Text.new(%{
          window_id: window_id,
          buffer: buffer,
          source_version: presentation.source_version,
          source_sequence: presentation.source_sequence,
          line: 1,
          byte: 2
        })

      state = MingaEditor.Mouse.handle_text_event(%{state | render: render}, event, target)
      captured = CodeHoverWorkflow.pointer_observation(state, 0, 0, event)
      assert %{window: ^window_id, buffer: ^buffer, position: {1, 2}} = captured
      timer = make_ref()
      armed = Mouse.accept_hover_timer(state.workspace.mouse, timer)
      window = SessionState.active_window_struct(state.workspace)
      viewport = MingaEditor.Viewport.put_top(window.viewport, 1)

      windows =
        Windows.replace_window(
          state.workspace.windows,
          window_id,
          Window.set_viewport(window, viewport)
        )

      scrolled =
        state.workspace |> SessionState.set_mouse(armed) |> SessionState.set_windows(windows)

      assert {:noreply, cleared} =
               MingaEditor.handle_info(
                 {:timeout, timer, {:mouse_hover_timeout, captured}},
                 %{state | workspace: scrolled}
               )

      assert Runtime.state(cleared.shell_runtime).hover_popup == nil

      state = CodeHoverWorkflow.open_pointer(state, captured)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 1, "character" => 2}}, _, ref}

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert %{anchor_row: 0, anchor_col: 0} = Runtime.state(state.shell_runtime).pending_hover

      TextInteractionIndex.discard(index, presentation)

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "Late hover"}}})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert open_current_pointer(state) == state
    end

    test "a raw pointer dwell cannot request documentation for text edited under a stationary pointer" do
      state = file_buffer_state("original\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())

      layout = MingaEditor.Layout.get(state)
      %{content: {row, left, _, _}} = MingaEditor.Layout.active_window_layout(layout, state)
      col = left + MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, 2) + 1
      observation = CodeHoverWorkflow.pointer_observation(state, row, col, nil)
      assert %{position: {0, 1}} = observation
      timer = make_ref()

      mouse =
        state.workspace.mouse |> Mouse.set_hover(row, col) |> Mouse.accept_hover_timer(timer)

      state = %{state | workspace: SessionState.set_mouse(state.workspace, mouse)}

      :ok = Buffer.replace_content(buffer, "replacement\n")

      assert {:noreply, updated} =
               MingaEditor.handle_info(
                 {:timeout, timer, {:mouse_hover_timeout, observation}},
                 state
               )

      refute_received {:lsp_request, "textDocument/hover", _, _, _}
      assert Runtime.state(updated.shell_runtime).pending_hover == nil

      open_current_pointer(updated)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 0, "character" => 1}}, _, ref}

      assert_receive {:fenced_lsp_request, ^ref, %{content: "replacement\n"}}
    end

    test "cursor and pointer hover map bare CR and clamp interior CRLF under UTF-8" do
      content = "a\ré😀\r\ncat\n"
      state = file_buffer_state(content)
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client(1, %{}, :utf16))
      :ok = Minga.Buffer.move_to(buffer, {1, 0})

      cursor_state = CodeHoverWorkflow.open_cursor(state)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 2, "character" => 0}}, _, cursor_ref}

      range_reply = %{
        "contents" => "Cat docs",
        "range" => %{
          "start" => %{"line" => 2, "character" => 0},
          "end" => %{"line" => 2, "character" => 3}
        }
      }

      {cursor_state, [:render_now]} =
        LspEventHandler.handle(cursor_state, {:lsp_response, cursor_ref, {:ok, range_reply}})

      assert %{code_range: {{1, 0}, {1, 3}}} =
               Runtime.state(cursor_state.shell_runtime).hover_popup

      pointed = state |> point_at(1, 0) |> open_current_pointer()

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 2, "character" => 0}}, _, pointer_ref}

      {pointed, [:render_now]} =
        LspEventHandler.handle(pointed, {:lsp_response, pointer_ref, {:ok, range_reply}})

      assert %{code_range: {{1, 0}, {1, 3}}} = Runtime.state(pointed.shell_runtime).hover_popup

      utf8_state = file_buffer_state(content)
      utf8_buffer = utf8_state.workspace.buffers.active
      register_lsp_client(utf8_buffer, start_fake_lsp_client(1, %{}, :utf8))
      :ok = Minga.Buffer.move_to(utf8_buffer, {0, 9})

      _utf8_cursor = CodeHoverWorkflow.open_cursor(utf8_state)

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 1, "character" => 6}}, _, _}
    end

    test "pointer hover rejects an older source_sequence even when undo aliases Buffer.version back" do
      state = file_buffer_state("one\ntarget\nthree\n")
      buffer = state.workspace.buffers.active
      window_id = state.workspace.windows.active
      register_lsp_client(buffer, start_fake_lsp_client())

      row = %Row{
        row_id: 7,
        row_type: :normal,
        buf_line: 1,
        text: "target",
        spans: [],
        content_hash: Row.compute_hash("target", [])
      }

      offset_map = SourceOffsetMap.new("target", "target", Minga.Core.Decorations.new(), 1)
      visual = VisualRow.new(row, offset_map, 0, 6, 0)
      {orig_version, orig_sequence} = Minga.Buffer.sync_revision(buffer)

      presentation =
        TextPresentation.new(
          window_id,
          buffer,
          orig_version,
          :displayed,
          {:windowed, {visual}},
          92,
          orig_sequence
        )

      index = TextInteractionIndex.new() |> TextInteractionIndex.publish(presentation)
      assert :ok = TextInteractionIndex.activate(index, window_id, 92)
      render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))

      event =
        TextEvent.new(%{
          window_id: window_id,
          presentation_id: 92,
          row_index: 0,
          row_id: 7,
          utf16_offset: 2,
          button: :none,
          event_type: :motion,
          mods: 0,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0,
          anchor: {0, 0}
        })

      stale_target =
        MingaEditor.Mouse.Target.Text.new(%{
          window_id: window_id,
          buffer: buffer,
          source_version: presentation.source_version,
          source_sequence: presentation.source_sequence,
          line: 1,
          byte: 2
        })

      state = MingaEditor.Mouse.handle_text_event(%{state | render: render}, event, stale_target)

      assert %{window: ^window_id, buffer: ^buffer} =
               observation = CodeHoverWorkflow.pointer_observation(state, 0, 0, event)

      :ok = Minga.Buffer.insert_text(buffer, "!")
      :ok = Minga.Buffer.Process.undo(buffer)
      {aliased_version, aliased_sequence} = Minga.Buffer.sync_revision(buffer)
      assert aliased_version == orig_version
      assert aliased_sequence > orig_sequence

      assert CodeHoverWorkflow.open_pointer(state, observation) == state
      refute_received {:lsp_request, "textDocument/hover", _, _, _}
    end

    test "empty or failed hover clears the loading view and distinguishes the keyboard notices" do
      for {response, notice} <- [
            {{:ok, nil}, "No hover information"},
            {{:ok, %{"contents" => "  "}}, "No hover information"},
            {{:ok, %{"range" => %{}}}, "No hover information"},
            {{:error, "unavailable"}, "Hover request failed"}
          ] do
        state = file_buffer_state("hello\n")
        register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
        state = CodeHoverWorkflow.open_cursor(state)
        assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
        {state, [:render_now]} = LspEventHandler.handle(state, {:lsp_response, ref, response})

        assert Runtime.state(state.shell_runtime).hover_popup == nil
        assert NoticeWorkflow.message(state) == notice
      end
    end

    test "an empty pointer hover never shows and leaves the notice alone" do
      state = file_buffer_state("one\ntwo\nthree\nfour\n")
      state = NoticeWorkflow.publish(state, "Existing notice")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      workspace =
        SessionState.set_mouse(state.workspace, Mouse.set_hover(state.workspace.mouse, 2, 20))

      state = open_current_pointer(%{state | workspace: workspace})
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      assert Runtime.state(state.shell_runtime).hover_popup == nil

      {state, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"contents" => "  "}}})

      assert Runtime.state(state.shell_runtime).hover_popup == nil
      assert Runtime.state(state.shell_runtime).pending_hover == nil
      assert NoticeWorkflow.message(state) == "Existing notice"
    end

    test "pointer hover shows documentation only once it arrives; K still shows loading" do
      state = file_buffer_state("hello world\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      pointed = state |> point_at(0, 1) |> open_current_pointer()
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      assert Runtime.state(pointed.shell_runtime).hover_popup == nil

      {pointed, [:render_now]} =
        LspEventHandler.handle(pointed, {:lsp_response, ref, {:ok, %{"contents" => "Docs"}}})

      assert HoverPopup.copy_text(Runtime.state(pointed.shell_runtime).hover_popup) == "Docs"

      asked = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, _ref}

      assert [{[{"Loading hover…", :plain}], :text}] =
               HoverPopup.display_lines(Runtime.state(asked.shell_runtime).hover_popup)
    end

    test "pointer over whitespace or past the end of the line requests no hover" do
      state = file_buffer_state("  hello world\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())

      for offset <- [0, 1, 7, 13, 40] do
        idle = state |> point_at(0, offset) |> open_current_pointer()
        assert Runtime.state(idle.shell_runtime).hover_popup == nil
        assert Runtime.state(idle.shell_runtime).pending_hover == nil
      end

      state |> point_at(0, 8) |> open_current_pointer()

      assert_receive {:lsp_request, "textDocument/hover",
                      %{"position" => %{"line" => 0, "character" => 8}}, _, _ref}

      # The same client reports the valid request after any earlier requests.
      refute_received {:lsp_request, "textDocument/hover", _, _, _}
    end

    for {cols, rows} <- [{120, 40}, {80, 24}] do
      test "raw gutter departure keeps code hover dismissed at #{cols}x#{rows}" do
        content = "caret\ntarget rest\n"
        state = file_buffer_state(content)
        buffer = state.workspace.buffers.active
        register_lsp_client(buffer, start_fake_lsp_client())

        frontend =
          MingaEditor.State.Frontend.new(
            backend: :tui,
            rendering: :disabled,
            terminal_viewport: MingaEditor.Viewport.new(unquote(rows), unquote(cols))
          )

        state = %{state | frontend: frontend}
        layout = MingaEditor.Layout.get(state)
        %{content: {row, col, _, _}} = MingaEditor.Layout.active_window_layout(layout, state)
        gutter_width = MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, 3)
        source_row = row + 1
        source_col = col + gutter_width + 2

        state = Router.dispatch_mouse(state, source_row, source_col, :none, 0, :motion, 1)
        assert %Mouse{hover: {:active, {^source_row, ^source_col}, timer}} = state.workspace.mouse
        assert is_reference(timer)
        Process.cancel_timer(timer)
        view = CodeHoverWorkflow.pointer_observation(state, source_row, source_col, nil)
        timeout = {:timeout, timer, {:mouse_hover_timeout, view}}
        assert {:noreply, state} = MingaEditor.handle_info(timeout, state)

        assert_receive {:lsp_request, "textDocument/hover",
                        %{"position" => %{"line" => 1, "character" => 2}}, _, ref}

        response = %{
          "contents" => "Exact target",
          "range" => %{
            "start" => %{"line" => 1, "character" => 0},
            "end" => %{"line" => 1, "character" => 6}
          }
        }

        {state, [:render_now]} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, response}})

        assert %{code_range: {{1, 0}, {1, 6}}} = Runtime.state(state.shell_runtime).hover_popup
        assert Minga.Buffer.cursor(buffer) == {0, 0}

        gutter_col = col + 1
        state = Router.dispatch_mouse(state, source_row, gutter_col, :none, 0, :motion, 1)
        assert Runtime.state(state.shell_runtime).hover_popup == nil
        assert %Mouse{hover: {:active, {^source_row, ^gutter_col}, nil}} = state.workspace.mouse
        assert CodeHoverWorkflow.pointer_observation(state, source_row, gutter_col, nil) == nil

        # A stale timer or direct legacy source lookup must not revive the hover.
        assert {:noreply, ^state} = MingaEditor.handle_info(timeout, state)
        assert open_current_pointer(state) == state
        assert Runtime.state(state.shell_runtime).pending_hover == nil
        refute_received {:lsp_request, "textDocument/hover", _, _, _}
        assert Minga.Buffer.cursor(buffer) == {0, 0}
        assert Minga.Buffer.content(buffer) == content

        # Presses retain the historical gutter-to-line-start mapping.
        Router.dispatch_mouse(state, source_row, gutter_col, :left, 0, :press, 1)
        assert Minga.Buffer.cursor(buffer) == {1, 0}
      end
    end

    test "pointer shows a diagnostic only inside its range; K shows the line's diagnostic" do
      state = file_buffer_state("hello world\n")

      uri =
        Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(state.workspace.buffers.active))

      Minga.Diagnostics.publish(:hover_test, uri, [
        %Minga.Diagnostics.Diagnostic{
          message: "Bad world",
          severity: :warning,
          range: %{start_line: 0, start_col: 6, end_line: 0, end_col: 11}
        }
      ])

      on_exit(fn -> Minga.Diagnostics.clear(:hover_test, uri) end)
      Call.state(Minga.Diagnostics)

      outside = state |> point_at(0, 1) |> open_current_pointer()
      assert Runtime.state(outside.shell_runtime).hover_popup == nil

      inside = state |> point_at(0, 7) |> open_current_pointer()

      assert HoverPopup.copy_text(Runtime.state(inside.shell_runtime).hover_popup) ==
               "▌ Warning\nBad world"

      asked = CodeHoverWorkflow.open_cursor(state)

      assert HoverPopup.copy_text(Runtime.state(asked.shell_runtime).hover_popup) ==
               "▌ Warning\nBad world"
    end

    test "inlay debounce clears the timer ref" do
      state = base_state()
      timer = make_ref()

      state =
        %{state | lsp: (&LSPState.set_inlay_hint_timer(&1, timer, 9)).(state.lsp)}

      {new_state, effects} = LspEventHandler.handle(state, :inlay_hint_scroll_debounce)

      assert new_state.lsp.inlay_hint_debounce_timer == nil
      assert effects == []
    end

    test "document highlight debounce clears the timer ref" do
      state = base_state()
      timer = make_ref()

      state =
        %{state | lsp: (&LSPState.set_highlight_timer(&1, timer)).(state.lsp)}

      {new_state, effects} = LspEventHandler.handle(state, :document_highlight_debounce)

      assert new_state.lsp.highlight_debounce_timer == nil
      assert effects == []
    end

    test "completion debounce writes the flushed completion trigger back and sends a request" do
      state =
        file_buffer_state("foo_bar\n")
        |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})

      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      identity = Minga.Buffer.file_sync_revision(buffer)
      timer = Process.send_after(self(), :unused, 10_000)
      register_lsp_client(buffer, client)

      trigger = %CompletionTrigger{
        phase: {:debounced, timer, [client], buffer, identity, {0, 0}},
        gen: 1
      }

      payload = CompletionPayload.new(1, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      {new_state, effects} =
        LspEventHandler.handle(state, {:timeout, timer, :completion_debounce})

      assert effects == []
      assert_receive {:lsp_request, "textDocument/completion", _params, _worker, ref}

      new_trigger = ModalWorkflow.completion_trigger(new_state)
      assert %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1} = new_trigger

      assert {:ok,
              {:completion_result,
               {^ref, :primary, {:lsp_client, ^client}, ^client, ^buffer, ^identity, session_id,
                1, {0, 0}}}} = LSPState.fetch_pending_request(new_state.lsp, ref)

      assert is_reference(session_id)
    end

    for {revision, documentation} <- [current: "Full docs", restored: ""] do
      @tag revision: revision, documentation: documentation
      test "legacy completion resolve publishes only on its exact revision (#{revision})", %{
        revision: revision,
        documentation: documentation
      } do
        state =
          file_buffer_state("hello\n")
          |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})

        buffer = state.workspace.buffers.active
        register_lsp_client(buffer, start_fake_lsp_client())

        item = %{"label" => "resolve-me", "kind" => 3, "sortText" => "resolve-me"}
        completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
        trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 2}
        payload = CompletionPayload.new(1, completion: completion, trigger: trigger)
        state = ModalWorkflow.transition(state, {:completion, payload})

        {state, []} = LspEventHandler.handle(state, {:completion_resolve, 2, item})
        assert_receive {:lsp_request, "completionItem/resolve", ^item, caller, ref}
        assert caller == self()

        if revision == :restored, do: restore_same_version(buffer)

        response = {:ok, Map.put(item, "documentation", "Full docs")}
        {resolved, [:render_now]} = LspEventHandler.handle(state, {:lsp_response, ref, response})

        assert Completion.selected_item(ModalWorkflow.completion(resolved)).documentation ==
                 documentation
      end
    end

    test "completion resolve sends and tracks nothing when the origin buffer is stale" do
      state =
        buffer_state("hello\n")
        |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})

      client = start_fake_lsp_client()
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, client)
      item = %{"label" => "resolve-me", "sortText" => "resolve-me"}
      completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 2}
      payload = CompletionPayload.new(1, completion: completion, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      monitor = Process.monitor(buffer)
      Process.exit(buffer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, _}

      {new_state, effects} = LspEventHandler.handle(state, {:completion_resolve, 2, item})

      assert effects == []
      assert new_state == state

      Call.state(client)
      refute_received {:lsp_request, "completionItem/resolve", _, _, _}
    end

    test "signature help sends and tracks nothing when cursor context capture fails" do
      state = file_buffer_state("call(")
      client = start_fake_lsp_client()
      buffer = buffer_that_dies_on_cursor_context()
      register_lsp_client(buffer, client)

      buffers = Buffers.set_active_override(state.workspace.buffers, buffer)

      workspace =
        state.workspace
        |> SessionState.set_buffers(buffers)
        |> SessionState.transition_mode(:insert)

      state = %{state | workspace: workspace}

      new_state = CompletionHandling.maybe_handle(state, true, ?(, 0)

      assert new_state == state
      assert_receive {:buffer_cursor_context_requested, ^buffer}
      assert {:ok, :utf16} = Minga.LSP.Client.ready_encoding(client)
      refute_received {:lsp_request, "textDocument/signatureHelp", _, _, _}
    end

    test "completion result that dies during cursor-context capture is taken without processing" do
      state = buffer_state("hello\n")
      client = start_fake_lsp_client()
      buffer = buffer_that_dies_on_cursor_context()
      register_lsp_client(buffer, client)
      ref = make_ref()
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)
      buffers = Buffers.set_active_override(state.workspace.buffers, buffer)

      workspace =
        state.workspace
        |> SessionState.set_buffers(buffers)
        |> SessionState.transition_mode(:insert)

      state = %{state | workspace: workspace}

      state =
        state
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_result, :primary, client, buffer, {nil, 7, 1}, 1, {0, 0}}
        )

      {new_state, effects} =
        handle_without_completion_worker(state, {:lsp_response, ref, {:ok, %{"items" => []}}})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert_receive {:buffer_cursor_context_requested, ^buffer}
    end

    test "signature help cannot adopt a caret moved after observing the trigger" do
      state = file_buffer_state("foo(")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client())
      :ok = Buffer.move_to(buffer, {0, 4})
      state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}

      assert {0, _state} =
               CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                 :ok = WorkspaceLsp.queue_after_capture(buffer, [{:move_to, {0, 0}}])
                 CompletionHandling.maybe_handle(state, true, ?(, 0)
               end)

      assert Buffer.cursor(buffer) == {0, 0}
    end

    for revision <- [:current, :restored] do
      @tag revision: revision
      test "signature help publishes only on its exact revision (#{revision})", %{
        revision: revision
      } do
        state = file_buffer_state("foo")
        buffer = state.workspace.buffers.active
        register_lsp_client(buffer, start_fake_lsp_client())
        :ok = Buffer.move_to(buffer, {0, 3})
        :ok = Buffer.insert_text(buffer, "(")
        state = %{state | workspace: SessionState.transition_mode(state.workspace, :insert)}

        state = CompletionHandling.maybe_handle(state, true, ?(, 0)

        assert_receive {:lsp_request, "textDocument/signatureHelp",
                        %{"position" => %{"line" => 0, "character" => 4}}, worker, ref}

        assert_receive {:fenced_lsp_request, ^ref, %{content: "foo("}}

        if revision == :restored, do: restore_same_version(buffer)

        response = %{
          "signatures" => [%{"label" => "foo(arg)", "parameters" => [%{"label" => "arg"}]}],
          "activeSignature" => 0,
          "activeParameter" => 0
        }

        send(worker, {:lsp_response, ref, {:ok, response}})
        assert_receive {:lsp_response, ^ref, {:ok, ^response}} = message
        {new_state, [:render_now]} = LspEventHandler.handle(state, message)

        assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
        help = Runtime.state(new_state.shell_runtime).signature_help

        case revision do
          :current -> assert %SignatureHelp{signatures: [%{label: "foo(arg)"}]} = help
          :restored -> assert help == nil
        end
      end
    end

    test "signature help maps bare CR lines and clamps interior CRLF under UTF-8" do
      content = "a\ré😀\r\ncat("
      state = file_buffer_state(content)
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_fake_lsp_client(1, %{}, :utf16))
      :ok = Minga.Buffer.move_to(buffer, {1, 4})
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | workspace: workspace}

      _state = CompletionHandling.maybe_handle(state, true, ?(, 0)

      assert_receive {:lsp_request, "textDocument/signatureHelp",
                      %{"position" => %{"line" => 2, "character" => 4}}, _, _}

      utf8_state = file_buffer_state(content)
      utf8_buffer = utf8_state.workspace.buffers.active
      register_lsp_client(utf8_buffer, start_fake_lsp_client(1, %{}, :utf8))
      :ok = Minga.Buffer.move_to(utf8_buffer, {0, 9})
      utf8_workspace = SessionState.transition_mode(utf8_state.workspace, :insert)
      utf8_state = %{utf8_state | workspace: utf8_workspace}

      _utf8_state = CompletionHandling.maybe_handle(utf8_state, true, ?(, 0)

      assert_receive {:lsp_request, "textDocument/signatureHelp",
                      %{"position" => %{"line" => 1, "character" => 6}}, _, _}
    end

    test "delayed hover response clears pending without touching or replaying a foreign shell" do
      state = file_buffer_state("hello\n")
      register_lsp_client(state.workspace.buffers.active, start_fake_lsp_client())
      state = CodeHoverWorkflow.open_cursor(state)
      assert_receive {:lsp_request, "textDocument/hover", _, _, ref}
      state = switch_to_fake_shell(state)

      foreign_shell_state = Runtime.state(state.shell_runtime)
      message_store = state.render.message_store
      response = {:ok, %{"contents" => %{"kind" => "markdown", "value" => "**hover**"}}}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state
      assert new_state.render.message_store == message_store

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).hover_popup == nil
      assert Runtime.state(restored.shell_runtime).notice.message == nil
    end

    test "delayed signature help clears pending without touching or replaying a foreign shell" do
      ref = make_ref()

      state = base_state()
      buffer = state.workspace.buffers.active

      state =
        state
        |> track_pending_request(
          ref,
          {:signature_help, self(), buffer, Minga.Buffer.file_sync_revision(buffer),
           Minga.Buffer.cursor(buffer)}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)
      message_store = state.render.message_store

      response =
        {:ok,
         %{
           "signatures" => [
             %{"label" => "foo(arg)", "parameters" => [%{"label" => "arg"}]}
           ],
           "activeSignature" => 0,
           "activeParameter" => 0
         }}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state
      assert new_state.render.message_store == message_store

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).signature_help == nil
    end

    test "delayed completion response does not spawn processing or replay after a shell switch" do
      ref = make_ref()
      state = base_state()
      buffer = state.workspace.buffers.active
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)

      state =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_result, :primary, self(), buffer, Minga.Buffer.file_sync_revision(buffer),
           1, {0, 0}}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)

      response =
        {:ok,
         %{
           "items" => [
             %{"label" => "hello", "kind" => 3, "sortText" => "hello"}
           ]
         }}

      {new_state, effects} =
        handle_without_completion_worker(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "delayed completion resolve clears pending without touching or replaying a foreign shell" do
      ref = make_ref()
      item = %{"label" => "resolved", "documentation" => "old", "sortText" => "resolved"}
      completion = Completion.new(Completion.parse_response(%{"items" => [item]}), {0, 0})
      state = base_state()
      buffer = state.workspace.buffers.active

      payload =
        CompletionPayload.new(1,
          completion: completion,
          trigger: %CompletionTrigger{gen: 1, phase: {:pending, {0, 0}}}
        )

      state =
        state
        |> Map.put(:workspace, SessionState.transition_mode(state.workspace, :insert))
        |> ModalWorkflow.transition({:completion, payload})
        |> track_pending_request(
          ref,
          {:completion_resolve, self(), buffer, Minga.Buffer.file_sync_revision(buffer), 1, item}
        )
        |> switch_to_fake_shell()

      foreign_shell_state = Runtime.state(state.shell_runtime)
      response = {:ok, %{"label" => "resolved", "documentation" => "new"}}

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_response, ref, response})

      assert effects == [:render_now]
      assert LSPState.fetch_pending_request(new_state.lsp, ref) == :error
      assert Runtime.state(new_state.shell_runtime) == foreign_shell_state

      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "delayed processed completion does not touch or replay a foreign shell" do
      trigger = %CompletionTrigger{gen: 7}
      payload = CompletionPayload.new(1, trigger: trigger)

      state =
        base_state()
        |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})
        |> ModalWorkflow.transition({:completion, payload})
        |> switch_to_fake_shell()

      processed =
        Completion.new(
          Completion.parse_response(%{
            "items" => [%{"label" => "hello", "kind" => 3, "sortText" => "hello"}]
          }),
          {0, 0}
        )

      new_state =
        CompletionHandling.apply_processed(
          state,
          7,
          :primary,
          processed,
          {0, 0},
          state.workspace.buffers.active,
          Minga.Buffer.file_sync_revision(state.workspace.buffers.active)
        )

      assert new_state == state
      restored = ShellWorkflow.switch(new_state, :traditional)
      assert Runtime.state(restored.shell_runtime).modal == :none
    end

    test "untracked completion response is ignored without trigger-local fallback" do
      state =
        buffer_state("hello\n")
        |> then(&%{&1 | workspace: SessionState.transition_mode(&1.workspace, :insert)})

      ref = make_ref()
      trigger = %CompletionTrigger{phase: {:pending, {0, 0}}, gen: 1}
      payload = CompletionPayload.new(1, trigger: trigger)
      state = ModalWorkflow.transition(state, {:completion, payload})

      completion_result = %{
        "items" => [
          %{
            "label" => "hello_world",
            "kind" => 3,
            "documentation" => "docs",
            "sortText" => "hello_world"
          }
        ]
      }

      {new_state, effects} =
        handle_without_completion_worker(state, {:lsp_response, ref, {:ok, completion_result}})

      assert effects == [:render_now]
      assert new_state == state
    end
  end

  defp handle_without_completion_worker(state, message) do
    assert {0, result} =
             CallCounter.count({Task.Supervisor, :start_child, 2}, fn ->
               LspEventHandler.handle(state, message)
             end)

    result
  end

  test "document highlights survive a client exiting without calling its capability mailbox" do
    state = file_buffer_state("hello\n")
    owner = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{"documentHighlightProvider" => true}, :utf16)
           send(owner, {:highlight_client_ready, self()})

           receive do
             {:"$gen_call", _from, :capabilities} ->
               send(owner, {:highlight_capability_requested, self()})

             :exit_now ->
               :ok
           end
         end}
      )

    assert_receive {:highlight_client_ready, ^client}
    ref = Process.monitor(client)
    send(client, :exit_now)
    assert_receive {:DOWN, ^ref, :process, ^client, :normal}
    register_lsp_client(state.workspace.buffers.active, client)

    assert MingaEditor.LspActions.document_highlight(state) == state
    refute_received {:highlight_capability_requested, ^client}
  end

  describe "smart selection source" do
    test "SPC c v asks the language server when one serves the buffer, not the syntax tree" do
      {state, _buffer} = selection_state("hello\n")

      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

      assert {:ok, {:selection_range, %{document: %{encoding: :utf16}}}} =
               LSPState.fetch_pending_request(state.lsp, ref)

      assert Minga.Editing.mode(state) == :normal
    end

    test "a delayed smart selection does not replace a newer visual selection" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

      state = Router.dispatch(state, ?v, 0)
      assert Minga.Editing.mode(state) == :visual
      assert Minga.Buffer.cursor(buffer) == {0, 0}

      state = selection_reply(state, ref, [selection_result(0, 5)])
      _state = Router.dispatch(state, ?d, 0)

      assert Minga.Buffer.content(buffer) == "ello world\n"
    end

    test "a delayed smart selection stays with the split that requested it" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      origin = state.workspace.windows.active

      state = Router.dispatch(state, ?\s, 0)
      state = Router.dispatch(state, ?w, 0)
      state = Router.dispatch(state, ?v, 0)
      state = Router.dispatch(state, ?\s, 0)
      state = Router.dispatch(state, ?w, 0)
      state = Router.dispatch(state, ?l, 0)
      assert state.workspace.windows.active != origin
      assert state.workspace.buffers.active == buffer
      assert Minga.Buffer.cursor(buffer) == {0, 0}

      state = selection_reply(state, ref, [selection_result(0, 5)])

      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    test "smart selection uses the producing server's negotiated character encoding in both directions" do
      for {encoding, expected_col} <- [utf8: 5, utf16: 3, utf32: 2] do
        {state, buffer} = selection_state("😀 a bbb\n", encoding)
        Minga.Buffer.move_to(buffer, {0, 5})
        state = smart_expand(state)

        assert_receive {:lsp_request, "textDocument/selectionRange",
                        %{"positions" => [%{"character" => ^expected_col}]}, _caller, ref}

        state = selection_reply(state, ref, [selection_result(expected_col, expected_col + 1)])
        _state = Router.dispatch(state, ?d, 0)
        assert Minga.Buffer.content(buffer) == "😀  bbb\n"
      end
    end

    test "leaving and recreating the original selection does not revive a pending reply" do
      {state, buffer} = selection_state("hello world\n")
      state = Router.dispatch(state, ?v, 0)
      state = menu_command(state, ?c, ?v)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

      state =
        state
        |> Router.dispatch(27, 0)
        |> Router.dispatch(?v, 0)

      state = selection_reply(state, ref, [selection_result(0, 5)])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == "ello world\n"
    end

    @tag :tmp_dir
    test "API commands cannot recreate a pending Visual request's owner", %{tmp_dir: dir} do
      path = Path.join(dir, "selection.txt")
      File.write!(path, "hello world")
      clipboard = Minga.Test.ClipboardFixture.start!()
      Hammox.stub(Minga.Clipboard.Mock, :write, fn _text -> :ok end)

      ctx =
        Minga.Test.EditorCase.start_editor("hello world",
          file_path: path,
          rendering: :disabled,
          clipboard_server: clipboard,
          events_registry: @events
        )

      Call.replace_state(ctx.editor, fn state ->
        %{state | lsp: LSPState.new(sync_table: @sync_table, sync_server: @sync)}
      end)

      register_lsp_client(ctx.buffer, start_fake_lsp_client())

      :ok = Minga.API.execute(:select_all, ctx.editor)
      assert Minga.API.mode(ctx.editor) == :visual
      cursor = Minga.Buffer.cursor(ctx.buffer)
      :ok = Minga.API.execute(:selection_expand, ctx.editor)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}

      :ok = Minga.API.execute(:cmd_copy, ctx.editor)
      assert Minga.API.mode(ctx.editor) == :normal
      :ok = Minga.API.execute(:select_all, ctx.editor)
      assert Minga.API.mode(ctx.editor) == :visual
      assert Minga.Buffer.cursor(ctx.buffer) == cursor

      send(ctx.editor, {:lsp_response, ref, {:ok, [selection_result(6, 11)]}})
      Minga.Test.EditorCase.send_key_sync(ctx, ?d)
      assert Minga.Buffer.content(ctx.buffer) == ""
    end

    test "a malformed empty leaf cannot expose a nonempty parent" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
      leaf = Map.put(selection_result(999, 999), "parent", selection_result(0, 5))
      state = selection_reply(state, ref, [leaf])

      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.content(buffer) == "hello world\n"
    end

    test "a reply that does not contain the requested caret cannot initiate Visual" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
      state = selection_reply(state, ref, [selection_result(6, 11)])

      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.content(buffer) == "hello world\n"
    end

    test "an invalid parent rejects the entire reply instead of installing a partial chain" do
      for parent <- [selection_result(0, 2), selection_result(0, 999), "invalid"] do
        {state, buffer} = selection_state("hello world\n")
        state = smart_expand(state)
        assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
        leaf = Map.put(selection_result(0, 5), "parent", parent)
        state = selection_reply(state, ref, [leaf])

        assert Minga.Editing.mode(state) == :normal
        assert Minga.Buffer.content(buffer) == "hello world\n"
      end
    end

    test "a non-list successful response leaves the current selection alone" do
      for malformed <- [
            selection_result(0, 5),
            [nil],
            [selection_result(0, 1), selection_result(0, 5)]
          ] do
        {state, buffer} = selection_state("hello world\n")
        state = smart_expand(state)
        assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
        state = selection_reply(state, ref, malformed)

        assert Minga.Editing.mode(state) == :normal
        assert Minga.Buffer.content(buffer) == "hello world\n"
      end
    end

    test "an empty caret range cannot select a parent in another part of the line" do
      {state, buffer} = selection_state("hello world\n")
      state = Router.dispatch(state, ?v, 0)
      state = menu_command(state, ?c, ?v)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
      leaf = Map.put(selection_result(0, 0), "parent", selection_result(6, 11))
      state = selection_reply(state, ref, [leaf])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == "ello world\n"
    end

    test "a caret at the exclusive end may select the preceding word" do
      {state, buffer} = selection_state("hello world\n")
      Minga.Buffer.move_to(buffer, {0, 5})
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
      state = selection_reply(state, ref, [selection_result(0, 5)])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == " world\n"
    end

    test "an endpoint inside a CRLF terminator is not an LSP line-content position" do
      {state, buffer} = selection_state("one\r\ntwo\r\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _, ref}
      state = selection_reply(state, ref, [selection_result(0, 4)])

      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.content(buffer) == "one\r\ntwo\r\n"
    end

    test "only the newest request can install a selection chain, in either reply order" do
      for order <- [:old_first, :new_first] do
        {state, buffer} = selection_state("hello world\n")
        state = smart_expand(state)
        assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, old_ref}
        state = smart_expand(state)
        assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, new_ref}

        old_reply = [selection_result(0, 5)]
        new_reply = [selection_result(0, 1)]

        state =
          case order do
            :old_first ->
              state = selection_reply(state, old_ref, old_reply)
              assert Minga.Editing.mode(state) == :normal
              selection_reply(state, new_ref, new_reply)

            :new_first ->
              state
              |> selection_reply(new_ref, new_reply)
              |> selection_reply(old_ref, old_reply)
          end

        assert Minga.Editing.mode(state) == :visual
        _state = Router.dispatch(state, ?d, 0)
        assert Minga.Buffer.content(buffer) == "ello world\n"
      end
    end

    test "a current reply builds a byte-indexed chain that expands and shrinks" do
      {state, buffer} = selection_state("😀 abc def\n")
      Minga.Buffer.move_to(buffer, {0, 5})
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(3, 6), "parent", selection_result(3, 10))
      state = selection_reply(state, ref, [leaf])

      assert MingaEditor.Editing.visual_anchor(state) == {0, 5}
      assert Minga.Buffer.cursor(buffer) == {0, 7}

      state = menu_command(state, ?c, ?v)
      assert Minga.Buffer.cursor(buffer) == {0, 11}

      state = menu_command(state, ?c, ?V)

      assert Minga.Buffer.cursor(buffer) == {0, 7}
      _state = Router.dispatch(state, ?d, 0)

      assert Minga.Buffer.content(buffer) == "😀  def\n"
      refute_received {:lsp_request, "textDocument/selectionRange", _, _, _}
    end

    test "a held reply cannot initiate Visual mode after a same-version restore" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

      restore_same_version(buffer)

      state = selection_reply(state, ref, [selection_result(0, 5)])
      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.cursor(buffer) == {0, 0}
    end

    test "a restore during selection commit cannot install the range" do
      {state, buffer} = selection_state("hello world\n")

      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      {path, version, sequence} = Buffer.file_sync_revision(buffer)

      Minga.Test.WorkspaceLsp.restore_after_capture(buffer, {0, 0})
      state = selection_reply(state, ref, [selection_result(0, 5)])

      assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(buffer)
      assert restored_sequence > sequence
      assert Minga.Editing.mode(state) == :normal
      assert Buffer.cursor(buffer) == {0, 0}
    end

    test "a confirmed selection reply applies while the client mailbox is suspended" do
      {state, buffer} = selection_state("hello world\n")
      [client] = Minga.LSP.SyncServer.clients_for_buffer(buffer, @sync_table)
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, worker, ref}
      state = flush_lsp_admitted(state, ref)

      :ok = :sys.suspend(client)

      try do
        send(worker, {:lsp_response, ref, {:ok, [selection_result(0, 5)]}})
        assert_receive {:lsp_response, ^ref, _} = reply

        task = Task.async(fn -> LspEventHandler.handle(state, reply) end)

        assert {:ok, {selected, [:render_now]}} =
                 Task.yield(task, wait_timeout()) || Task.shutdown(task, :brutal_kill)

        assert Minga.Editing.mode(selected) == :visual
        assert Buffer.cursor(buffer) == {0, 4}
      after
        :ok = :sys.resume(client)
      end
    end

    test "a caret move during selection commit cannot install the range" do
      {state, buffer} = selection_state("hello world\n")

      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      snapshot = Buffer.file_sync_revision(buffer)

      Minga.Test.WorkspaceLsp.queue_after_capture(buffer, [{:move_to, {0, 6}}])
      state = selection_reply(state, ref, [selection_result(0, 5)])

      assert Buffer.file_sync_revision(buffer) == snapshot
      assert Buffer.cursor(buffer) == {0, 6}
      assert Minga.Editing.mode(state) == :normal
    end

    test "expanding after a same-version restore waits for a fresh range before moving" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(0, 5), "parent", selection_result(0, 11))
      state = selection_reply(state, ref, [leaf])
      assert Minga.Buffer.cursor(buffer) == {0, 4}

      restore_same_version(buffer)

      state = MingaEditor.LspActions.selection_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, fresh_ref}
      assert fresh_ref != ref

      assert {:ok, {:selection_range, _origin}} =
               LSPState.fetch_pending_request(state.lsp, fresh_ref)

      assert Minga.Editing.mode(state) == :visual
      assert MingaEditor.Editing.visual_anchor(state) == {0, 0}
      assert Minga.Buffer.cursor(buffer) == {0, 4}

      state = selection_reply(state, fresh_ref, [selection_result(0, 11)])
      assert Minga.Editing.mode(state) == :visual
      assert MingaEditor.Editing.visual_anchor(state) == {0, 0}
      assert Minga.Buffer.cursor(buffer) == {0, 10}
    end

    test "shrinking after a same-version restore cannot replay the narrower range" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(0, 5), "parent", selection_result(0, 11))
      state = selection_reply(state, ref, [leaf])
      state = MingaEditor.LspActions.selection_expand(state)
      assert Minga.Buffer.cursor(buffer) == {0, 10}

      restore_same_version(buffer)

      state = MingaEditor.LspActions.selection_shrink(state)
      assert Minga.Editing.mode(state) == :visual
      assert MingaEditor.Editing.visual_anchor(state) == {0, 0}
      assert Minga.Buffer.cursor(buffer) == {0, 10}
    end

    test "a current half-open range ending after an emoji deletes the whole emoji, not the next character" do
      {state, buffer} = selection_state("😀abc\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      state = selection_reply(state, ref, [selection_result(0, 2)])
      _state = Router.dispatch(state, ?d, 0)

      assert Minga.Buffer.content(buffer) == "abc\n"
    end

    test "ranges ending at the next line's beginning include exactly its preceding separator" do
      for separator <- ["\n", "\r\n"], tail <- ["two" <> separator, ""] do
        {state, buffer} = selection_state("one" <> separator <> tail)
        Minga.Buffer.move_to(buffer, {0, 1})
        state = smart_expand(state)
        assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}

        result = %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 1},
            "end" => %{"line" => 1, "character" => 0}
          }
        }

        state = selection_reply(state, ref, [result])
        _state = Router.dispatch(state, ?d, 0)
        assert Minga.Buffer.content(buffer) == "o" <> tail
      end
    end

    test "an empty leaf selects its nonempty parent, never an adjacent character" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(0, 0), "parent", selection_result(0, 5))
      state = selection_reply(state, ref, [leaf])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == " world\n"
    end

    test "an entirely empty reply does not initiate a visual selection" do
      {state, buffer} = selection_state("hello world\n")
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      state = selection_reply(state, ref, [selection_result(0, 0)])
      assert Minga.Editing.mode(state) == :normal
      assert Minga.Buffer.cursor(buffer) == {0, 0}
      assert Minga.Buffer.content(buffer) == "hello world\n"
    end

    test "a range ending at EOF without a newline deletes only the requested text" do
      {state, buffer} = selection_state("one two")
      Minga.Buffer.move_to(buffer, {0, 4})
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      state = selection_reply(state, ref, [selection_result(4, 7)])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == "one "
    end

    test "a new selection in a different same-buffer pane does not walk the old chain" do
      {state, buffer} = selection_state("hello world\n")
      state = menu_command(state, ?w, ?v)
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(0, 1), "parent", selection_result(0, 5))
      state = selection_reply(state, ref, [leaf])
      origin = state.workspace.windows.active
      state = menu_command(state, ?w, ?l)
      assert state.workspace.windows.active != origin
      assert state.workspace.buffers.active == buffer
      assert Minga.Buffer.cursor(buffer) == {0, 0}
      state = Router.dispatch(state, ?v, 0)
      _state = menu_command(state, ?c, ?v)
      assert Minga.Buffer.cursor(buffer) == {0, 0}
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, _new_ref}
    end

    test "a new selection in a different file does not walk the old chain" do
      {state, buffer} = selection_state("hello world\n")
      {_other_state, other} = selection_state("other words\n")
      buffers = Buffers.replace_list(state.workspace.buffers, [buffer, other], 0)
      state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      leaf = Map.put(selection_result(0, 1), "parent", selection_result(0, 5))
      state = selection_reply(state, ref, [leaf])
      state = menu_command(state, ?b, ?n)

      assert state.workspace.buffers.active == other
      assert Minga.Buffer.cursor(other) == {0, 0}

      state =
        if Minga.Editing.mode(state) == :normal,
          do: Router.dispatch(state, ?v, 0),
          else: state

      state = menu_command(state, ?c, ?v)

      # Wait for the async request before deleting, because deletion invalidates its document revision.
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, _new_ref}
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(other) == "ther words\n"
      assert Minga.Buffer.content(buffer) == "hello world\n"
    end

    test "a current response is accepted from the capable server behind a linter" do
      {state, buffer} = selection_state("hello world\n")
      [provider] = Minga.LSP.SyncServer.clients_for_buffer(buffer, @sync_table)
      linter = start_unresponsive_lsp_client(%{"hoverProvider" => true})
      Minga.LSP.SyncServer.put_clients(buffer, [linter, provider], @sync_table)
      state = smart_expand(state)
      assert_receive {:lsp_request, "textDocument/selectionRange", _params, _caller, ref}
      state = selection_reply(state, ref, [selection_result(0, 5)])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == " world\n"
    end

    test "a server without selectionRange support leaves smart selection to the syntax tree" do
      state = file_buffer_state("hello\n")
      buffer = state.workspace.buffers.active
      register_lsp_client(buffer, start_unresponsive_lsp_client(%{"hoverProvider" => true}))

      assert {0, state} =
               CallCounter.count({Minga.LSP.SyncServer, :request_document_async, 6}, fn ->
                 MingaEditor.LspActions.selection_expand(state)
               end)

      # No parser serves this test buffer, so the syntax tree has nothing to offer either.
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
               "No larger syntax node to select"
    end

    test "smart selection maps bare CR positions both ways and clamps interior CRLF under UTF-8" do
      content = "a\ré😀\r\ncat\n"
      {state, buffer} = selection_state(content, :utf16)
      :ok = Minga.Buffer.move_to(buffer, {1, 0})

      state = smart_expand(state)

      assert_receive {:lsp_request, "textDocument/selectionRange",
                      %{"positions" => [%{"line" => 2, "character" => 0}]}, _caller, ref}

      result = %{
        "range" => %{
          "start" => %{"line" => 2, "character" => 0},
          "end" => %{"line" => 2, "character" => 3}
        }
      }

      state = selection_reply(state, ref, [result])
      _state = Router.dispatch(state, ?d, 0)
      assert Minga.Buffer.content(buffer) == "a\ré😀\r\n\n"

      {utf8_state, utf8_buffer} = selection_state("a\ré😀\ncat\n", :utf8)
      :ok = Buffer.move_to(utf8_buffer, {0, 8})
      :ok = Buffer.insert_text(utf8_buffer, "\r")
      assert Buffer.cursor(utf8_buffer) == {0, 9}

      utf8_state = smart_expand(utf8_state)

      assert_receive {:lsp_request, "textDocument/selectionRange",
                      %{"positions" => [%{"line" => 1, "character" => 6}]}, _caller, utf8_ref}

      range = %{
        "range" => %{
          "start" => %{"line" => 1, "character" => 0},
          "end" => %{"line" => 1, "character" => 6}
        }
      }

      selected = selection_reply(utf8_state, utf8_ref, [range])
      _state = Router.dispatch(selected, ?d, 0)
      assert Buffer.content(utf8_buffer) == "a\r\r\ncat\n"
    end
  end

  defp selection_state(content, encoding \\ :utf16) do
    state = file_buffer_state(content)

    frontend =
      start_supervised!(
        {Minga.Test.RecordingFrontend, owner: self()},
        id: {:selection_frontend, make_ref()}
      )

    state = %{state | frontend: %MingaEditor.State.Frontend{port_manager: frontend}}
    buffer = state.workspace.buffers.active
    register_lsp_client(buffer, start_fake_lsp_client(1, %{}, encoding))
    {state, buffer}
  end

  # Reproduce version_only_misses_undo: edit and restore without changing editor-owned context.
  defp restore_same_version(buffer) do
    {path, version, sequence} = Buffer.file_sync_revision(buffer)
    cursor = Buffer.cursor(buffer)
    content = Buffer.content(buffer)
    :ok = Buffer.break_undo_coalescing(buffer)
    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.undo(buffer)
    :ok = Buffer.move_to(buffer, cursor)

    assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(buffer)
    assert restored_sequence > sequence
    assert Buffer.content(buffer) == content
    assert Buffer.cursor(buffer) == cursor
  end

  defp smart_expand(state) do
    state
    |> Router.dispatch(?\s, 0)
    |> Router.dispatch(?c, 0)
    |> Router.dispatch(?v, 0)
  end

  # The mode pill exposes the full leader menu in Visual mode.
  defp menu_command(state, group, key) do
    state
    |> MingaEditor.Input.WhichKey.open()
    |> Router.dispatch(group, 0)
    |> Router.dispatch(key, 0)
  end

  defp selection_result(first, last) do
    %{
      "range" => %{
        "start" => %{"line" => 0, "character" => first},
        "end" => %{"line" => 0, "character" => last}
      }
    }
  end

  defp selection_reply(state, ref, result) do
    state = flush_lsp_admitted(state, ref)
    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, result}})
    state
  end

  defp flush_lsp_admitted(state, ref) do
    assert_receive {:lsp_document_admitted, ^ref, _context} = message
    {state, _effects} = LspEventHandler.handle(state, message)
    state
  end

  defp start_unresponsive_lsp_client(capabilities) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(capabilities, :utf16)
           send(parent, {:lsp_client_ready, self()})

           receive do
             :finish -> :ok
           end
         end},
        id: {:unresponsive_lsp_client, make_ref()}
      )

    assert_receive {:lsp_client_ready, ^client}
    client
  end

  describe "formatting response" do
    for {encoding, start_col, end_col} <- [utf8: {5, 6}, utf16: {3, 4}, utf32: {2, 3}] do
      test "applies emoji-adjacent edits using negotiated #{encoding}" do
        encoding = unquote(encoding)
        start_col = unquote(start_col)
        end_col = unquote(end_col)
        state = buffer_state("a😀b\n")
        buf = state.workspace.buffers.active
        version = Minga.Buffer.version(buf)
        ref = make_ref()
        state = track_format(state, ref, buf, version, encoding: encoding)

        edits = [
          %{
            "range" => %{
              "start" => %{"line" => 0, "character" => start_col},
              "end" => %{"line" => 0, "character" => end_col}
            },
            "newText" => "B"
          }
        ]

        {new_state, effects} =
          LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

        assert effects == [:render_now]
        assert Minga.Buffer.content(buf) == "a😀B\n"
        refute LSPState.format_active?(new_state.lsp, ref)
      end
    end

    test "skips edits when buffer version changed (staleness guard)" do
      state = base_state()
      buf = state.workspace.buffers.active
      old_version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, old_version)

      Minga.Buffer.replace_content(buf, "modified content\n")

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "STALE"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "modified content\n"
      assert NoticeWorkflow.message(new_state) =~ "Buffer changed"
    end

    test "a mutation queued after the LSP content read makes the commit stale" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, version)

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "STALE"
        }
      ]

      :ok = :sys.suspend(buf)

      task =
        Task.async(fn ->
          receive do
            :apply_result ->
              LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})
          end
        end)

      task_pid = task.pid
      1 = :erlang.trace(task_pid, true, [:send])
      send(task_pid, :apply_result)

      assert_receive {:trace, ^task_pid, :send, {:"$gen_call", {_from, _tag}, :text_snapshot},
                      ^buf}

      insert_tag = make_ref()

      send(
        buf,
        {:"$gen_call", {self(), insert_tag}, {:insert_text, "!", Minga.Buffer.EditSource.user()}}
      )

      :ok = :sys.resume(buf)
      assert_receive {^insert_tag, :ok}
      {new_state, effects} = Task.await(task, wait_timeout())

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "!line one\nline two\nline three"
      assert NoticeWorkflow.message(new_state) =~ "Buffer changed"
    end

    test "does not apply edits to a read-only buffer" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      :ok = Minga.Buffer.set_read_only(buf, true)
      ref = make_ref()
      state = track_format(state, ref, buf, version)

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "READ ONLY"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) =~ "line one"
      assert NoticeWorkflow.message(new_state) =~ "read-only"
    end

    test "drops edits when the target buffer exited" do
      state = base_state()
      buf = state.workspace.buffers.active
      version = Minga.Buffer.version(buf)
      ref = make_ref()
      state = track_format(state, ref, buf, version)
      monitor = Process.monitor(buf)
      Process.exit(buf, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^buf, :killed}

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "CLOSED"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "closed"
    end

    test "handles nil response (no formatting changes)" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, nil}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "No formatting changes"
    end

    test "empty edits release ownership without changing buffer state" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      content = Minga.Buffer.content(buf)
      version = Minga.Buffer.version(buf)
      dirty? = Minga.Buffer.dirty?(buf)
      cursor = Minga.Buffer.cursor(buf)
      undo_source = BufferProcess.last_undo_source(buf)
      state = track_format(state, ref, buf, version)

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == content
      assert Minga.Buffer.version(buf) == version
      assert Minga.Buffer.dirty?(buf) == dirty?
      assert Minga.Buffer.cursor(buf) == cursor
      assert BufferProcess.last_undo_source(buf) == undo_source
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) == "No formatting changes"
    end

    test "malformed successful response is skipped without crashing the handler" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, %{"edits" => :invalid}}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) == "Invalid LSP formatting response skipped"
    end

    test "handles error response" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:error, :timeout}})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Format error"
    end

    test "rejects invalid or overlapping server edits without changing content" do
      state = base_state()
      buf = state.workspace.buffers.active
      ref = make_ref()
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "first"
        },
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 4},
            "end" => %{"line" => 0, "character" => 9}
          },
          "newText" => "second"
        }
      ]

      {new_state, effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      assert NoticeWorkflow.message(new_state) =~ "Invalid LSP"
    end
  end

  describe "format timer events" do
    test "spinner shows status when format is still pending" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_spinner, ref})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Formatting"
    end

    test "spinner is no-op when format already completed" do
      state = base_state()
      ref = make_ref()

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_spinner, ref})

      assert effects == []
      assert new_state == state
    end

    test "cancellable shows Esc hint when format is still pending" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_cancellable, ref})

      assert effects == [:render_now]
      assert NoticeWorkflow.message(new_state) =~ "Esc to cancel"
    end

    test "timeout drops pending and sets timeout status" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, 0)

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert effects == [:render_now]
      refute LSPState.format_active?(new_state.lsp, ref)
      assert NoticeWorkflow.message(new_state) =~ "timed out"
      assert_receive {:lsp_cancel, ^ref}
    end

    test "late response after timeout is ignored" do
      state = base_state()
      ref = make_ref()
      buf = state.workspace.buffers.active
      state = track_format(state, ref, buf, Minga.Buffer.version(buf))

      {timed_out, [:render_now]} =
        LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert_receive {:lsp_cancel, ^ref}

      edits = [
        %{
          "range" => %{
            "start" => %{"line" => 0, "character" => 0},
            "end" => %{"line" => 0, "character" => 8}
          },
          "newText" => "LATE"
        }
      ]

      {after_late, effects} =
        LspEventHandler.handle(timed_out, {:lsp_response, ref, {:ok, edits}})

      assert effects == [:render_now]
      assert Minga.Buffer.content(buf) == "line one\nline two\nline three"
      assert NoticeWorkflow.message(after_late) =~ "timed out"
    end

    test "timeout is no-op when format already completed" do
      state = base_state()
      ref = make_ref()

      {new_state, effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

      assert effects == []
      assert new_state == state
    end
  end

  defp track_definition(state, ref, context, tab_id, cursor) do
    %{
      state
      | lsp:
          LSPState.track_navigation_request(
            state.lsp,
            ref,
            :definition,
            context,
            tab_id,
            cursor,
            MingaEditor.Input.Ordered.focus_stamp(state)
          )
    }
  end

  defp track_pending_request(
         state,
         ref,
         {:response, kind, client, buffer, snapshot, tab_id, cursor}
       ) do
    %{
      state
      | lsp:
          LSPState.track_response_request(
            state.lsp,
            ref,
            kind,
            client,
            buffer,
            snapshot,
            tab_id,
            cursor
          )
    }
  end

  defp track_pending_request(
         state,
         ref,
         {:completion_result, role, client, buffer, snapshot, gen, trigger_pos}
       ) do
    %{
      state
      | lsp:
          LSPState.track_completion_result_request(
            state.lsp,
            ref,
            role,
            client,
            buffer,
            snapshot,
            gen,
            trigger_pos
          )
    }
  end

  defp track_pending_request(
         state,
         ref,
         {:completion_resolve, client, buffer, snapshot, gen, raw_item}
       ) do
    %{
      state
      | lsp:
          LSPState.track_completion_resolve_request(
            state.lsp,
            ref,
            client,
            buffer,
            snapshot,
            gen,
            raw_item
          )
    }
  end

  defp track_pending_request(state, ref, {:signature_help, client, buffer, snapshot, cursor}) do
    %{
      state
      | lsp:
          LSPState.track_signature_help_request(state.lsp, ref, client, buffer, snapshot, cursor)
    }
  end

  defp track_format(state, ref, buffer, version, opts \\ []) do
    {path, _current_version, sequence} = Minga.Buffer.file_sync_revision(buffer)

    operation =
      FormatOperation.new(
        client: Keyword.get(opts, :client, start_fake_lsp_client()),
        ref: ref,
        buffer: buffer,
        identity: {path, version, sequence},
        encoding: Keyword.get(opts, :encoding, :utf8),
        spinner_timer: make_ref(),
        cancellable_timer: make_ref(),
        timeout_timer: make_ref(),
        admitted?: true
      )

    %{state | lsp: (&LSPState.track_format(&1, operation)).(state.lsp)}
  end

  defp code_lens_response(title) do
    %{
      "range" => %{"start" => %{"line" => 0, "character" => 0}},
      "command" => %{"title" => title}
    }
  end

  defp unresolved_code_lens_response do
    %{"range" => %{"start" => %{"line" => 0, "character" => 0}}, "data" => %{"id" => 1}}
  end

  defp inlay_hint_response(label) do
    %{"position" => %{"line" => 0, "character" => 0}, "label" => label}
  end

  defp lsp_location(buffer, line, col) do
    %{
      "uri" => Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer)),
      "range" => %{"start" => %{"line" => line, "character" => col}}
    }
  end

  defp switch_to_fake_shell(state) do
    entry = %Entry{
      id: :fake,
      source: {:extension, :lsp_handler_fake_shell},
      module: FakeShell,
      display_name: "Fake",
      description: "Fake shell",
      capabilities: [:tui],
      generation: 1
    }

    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})

    extension_surfaces =
      ExtensionSurfaces.new(
        sidebar_registry: table,
        events_registry: @events,
        shell_registry_snapshot: Snapshot.from_entries([Runtime.default_entry(), entry])
      )

    ShellWorkflow.switch(%{state | extension_surfaces: extension_surfaces}, :fake)
  end

  defp base_state do
    buffer_state("line one\nline two\nline three")
  end

  defp buffer_state(content) do
    buffer =
      start_supervised!({BufferProcess, content: content, events_registry: @events},
        id: {:buffer, make_ref()}
      )

    workspace = workspace_for(buffer)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      lsp: LSPState.new(sync_table: @sync_table, sync_server: @sync),
      extension_surfaces: ExtensionSurfaces.new(events_registry: @events),
      workspace: workspace
    }
  end

  defp register_lsp_client(buffer, client) do
    Minga.LSP.SyncServer.put_clients(buffer, [client], @sync_table)
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer, @sync_table) end)
  end

  defp document_context(client, buffer) do
    snapshot = Minga.Buffer.text_snapshot(buffer)
    uri = Minga.LSP.SyncServer.path_to_uri(Minga.Buffer.file_path(buffer))
    doc = Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)
    baselines = %{uri => doc}

    if Process.info(client, :status) != {:status, :suspended} do
      GenServer.call(client, {:merge_open_documents, baselines})
    end

    %Minga.LSP.DocumentContext{
      client: client,
      buffer: buffer,
      uri: uri,
      buffer_file_path: snapshot.file_path,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence,
      lsp_version: 1,
      workspace_baselines: baselines,
      open_targets: %{
        Buffer.file_identity(snapshot.file_path) =>
          {buffer, Minga.Buffer.TextSnapshot.identity(snapshot)}
      },
      encoding: :utf16
    }
  end

  defp workspace_baselines(buffers) do
    Map.new(buffers, fn buffer ->
      uri = buffer |> Minga.Buffer.file_path() |> Minga.LSP.SyncServer.path_to_uri()
      {uri, Minga.LSP.Client.OpenDocument.open(uri, buffer, Minga.Buffer.text_snapshot(buffer))}
    end)
  end

  defp rename_target_edit do
    %{
      "range" => %{
        "start" => %{"line" => 0, "character" => 2},
        "end" => %{"line" => 0, "character" => 8}
      },
      "newText" => "renamed"
    }
  end

  defp open_current_pointer(state) do
    observation =
      case Mouse.hover_sample(state.workspace.mouse) do
        %TextEvent{anchor: {row, col}} = event ->
          CodeHoverWorkflow.pointer_observation(state, row, col, event)

        {row, col} ->
          CodeHoverWorkflow.pointer_observation(state, row, col, nil)
      end

    CodeHoverWorkflow.open_pointer(state, observation)
  end

  # Publishes one displayed row for `line` and rests the pointer on `utf16_offset` within it.
  defp point_at(state, line, utf16_offset) do
    buffer = state.workspace.buffers.active
    window_id = state.workspace.windows.active
    [text] = Minga.Buffer.lines(buffer, line, 1)

    row = %Row{
      row_id: 7,
      row_type: :normal,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }

    offset_map = SourceOffsetMap.new(text, text, Minga.Core.Decorations.new(), line)
    visual = VisualRow.new(row, offset_map, 0, String.length(text), 0)
    {version, sequence} = Minga.Buffer.sync_revision(buffer)
    presentation_id = System.unique_integer([:positive])

    presentation =
      TextPresentation.new(
        window_id,
        buffer,
        version,
        :displayed,
        {:windowed, {visual}},
        presentation_id,
        sequence
      )

    index = TextInteractionIndex.new() |> TextInteractionIndex.publish(presentation)
    :ok = TextInteractionIndex.activate(index, window_id, presentation_id)
    render = Render.connect_renderer(state.render, self(), TextInteractionIndex.reader(index))

    event =
      TextEvent.new(%{
        window_id: window_id,
        presentation_id: presentation_id,
        row_index: 0,
        row_id: 7,
        utf16_offset: utf16_offset,
        button: :none,
        event_type: :motion,
        mods: 0,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0,
        anchor: {0, utf16_offset}
      })

    {mouse, _timer, _schedule?} =
      Mouse.prepare_hover(state.workspace.mouse, 0, utf16_offset, text_event: event)

    %{state | render: render, workspace: SessionState.set_mouse(state.workspace, mouse)}
  end

  defp move_hover_pointer(state, anchor) do
    window = state.workspace.windows.active
    buffer = state.workspace.buffers.active
    {version, sequence} = Minga.Buffer.sync_revision(buffer)

    target =
      MingaEditor.Mouse.Target.Text.new(%{
        window_id: window,
        buffer: buffer,
        source_version: version,
        source_sequence: sequence,
        line: 2,
        byte: 1
      })

    event =
      TextEvent.new(%{
        window_id: window,
        presentation_id: 1,
        row_index: 2,
        row_id: 1,
        utf16_offset: 1,
        button: :none,
        event_type: :motion,
        mods: 0,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0,
        anchor: anchor
      })

    MingaEditor.Mouse.handle_text_event(state, event, target)
  end

  defp place_secondary_outside_active_tab(state, buffer, placement) do
    buffers = Buffers.replace_list(state.workspace.buffers, [state.workspace.buffers.active], 0)
    state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    case placement do
      :inactive_tab ->
        tabs = TabBar.new(Tab.new_file(1, "active.ex"))
        {tabs, secondary} = TabBar.insert(tabs, :file, "secondary.ex")

        tabs =
          TabBar.update_context(tabs, secondary.id, TabContext.snapshot(workspace_for(buffer)))

        tabs = TabBar.update_context(tabs, 1, TabContext.snapshot(state.workspace))

        shell =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            Runtime.state(state.shell_runtime),
            tabs
          )

        %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}

      :retained ->
        BufferRegistry.retain_unplaced_file(state, buffer)
    end
  end

  defp file_buffer_state(content) do
    path =
      Path.join(
        System.tmp_dir!(),
        "lsp-event-handler-#{System.unique_integer([:positive])}.ex"
      )

    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, content: content, events_registry: @events},
        id: {:buffer, make_ref()}
      )

    workspace = workspace_for(buffer)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      lsp: LSPState.new(sync_table: @sync_table, sync_server: @sync),
      extension_surfaces: ExtensionSurfaces.new(events_registry: @events),
      workspace: workspace
    }
  end

  defp two_file_buffer_state(target_content \\ "inactive\n") do
    inactive_path = tmp_lsp_path("inactive")
    active_path = tmp_lsp_path("active")
    File.write!(inactive_path, target_content)
    File.write!(active_path, "active\n")
    on_exit(fn -> File.rm(inactive_path) end)
    on_exit(fn -> File.rm(active_path) end)

    inactive_buffer =
      start_supervised!(
        {BufferProcess,
         file_path: inactive_path, content: target_content, events_registry: @events},
        id: {:buffer, make_ref()}
      )

    active_buffer =
      start_supervised!(
        {BufferProcess, file_path: active_path, content: "active\n", events_registry: @events},
        id: {:buffer, make_ref()}
      )

    active_viewport = %{MingaEditor.Viewport.new(9, 80, 0) | top: 7}
    terminal_viewport = %{MingaEditor.Viewport.new(3, 80) | top: 2}
    workspace = workspace_for(active_buffer)
    active_window = Window.set_viewport(workspace.windows.map[1], active_viewport)

    workspace = %{
      workspace
      | buffers: %Buffers{
          active: active_buffer,
          list: [inactive_buffer, active_buffer],
          active_index: 1
        },
        windows: %{workspace.windows | map: %{1 => active_window}}
    }

    {%EditorState{
       frontend: %MingaEditor.State.Frontend{
         port_manager: self(),
         terminal_viewport: terminal_viewport
       },
       lsp: LSPState.new(sync_table: @sync_table, sync_server: @sync),
       extension_surfaces: ExtensionSurfaces.new(events_registry: @events),
       workspace: workspace
     }, inactive_path, active_path}
  end

  defp buffer_that_dies_on_version(path) do
    test = self()

    spawn(fn ->
      receive do
        {:"$gen_call", from, :file_path} ->
          GenServer.reply(from, path)
          stale_version_buffer_loop(path)

        {:"$gen_call", _from, :file_sync_revision} ->
          exit(:version_probe)

        {:"$gen_call", _from, :cursor_context} ->
          exit(:version_probe)

        other ->
          send(test, {:unexpected_stale_buffer_message, other})
      end
    end)
  end

  defp stale_version_buffer_loop(path) do
    receive do
      {:"$gen_call", from, :file_path} ->
        GenServer.reply(from, path)
        stale_version_buffer_loop(path)

      {:"$gen_call", from, :cursor} ->
        GenServer.reply(from, {0, 1})
        stale_version_buffer_loop(path)

      {:"$gen_call", _from, :version} ->
        exit(:version_probe)

      {:"$gen_call", _from, :file_sync_revision} ->
        exit(:version_probe)

      {:"$gen_call", _from, :cursor_context} ->
        exit(:version_probe)
    end
  end

  defp buffer_that_dies_on_cursor_context do
    test = self()

    spawn(fn ->
      receive do
        {:"$gen_call", _from, :cursor_context} ->
          send(test, {:buffer_cursor_context_requested, self()})
          exit(:context_probe)

        other ->
          send(test, {:unexpected_context_death_buffer_message, other})
      end
    end)
  end

  defp tmp_lsp_path(name) do
    Path.join(
      System.tmp_dir!(),
      "lsp-event-handler-#{name}-#{System.unique_integer([:positive])}.ex"
    )
  end

  defp workspace_for(buffer) do
    %MingaEditor.Session.State{
      editing: VimState.new(),
      buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buffer, 24, 80)},
        active: 1,
        next_id: 2
      }
    }
  end

  defmodule FakeLspClient do
    @moduledoc false
    use GenServer

    @spec start_link(tuple()) :: GenServer.on_start()
    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

    @impl true
    def init({parent, valid_wire_version, workspace_baselines, encoding}) do
      capabilities = %{
        "codeLensProvider" => true,
        "inlayHintProvider" => true,
        "documentHighlightProvider" => true,
        "selectionRangeProvider" => true
      }

      Minga.LSP.Client.Metadata.publish(capabilities, encoding)
      Minga.LSP.Client.Metadata.publish_open_documents(workspace_baselines)

      {:ok,
       %{
         parent: parent,
         valid_wire_version: valid_wire_version,
         workspace_baselines: workspace_baselines,
         encoding: encoding
       }}
    end

    @impl true
    def handle_call(:capabilities, _from, state) do
      {:reply,
       %{
         "codeLensProvider" => true,
         "inlayHintProvider" => true,
         "documentHighlightProvider" => true,
         "selectionRangeProvider" => true
       }, state}
    end

    def handle_call(:encoding, _from, state), do: {:reply, state.encoding, state}
    def handle_call(:ready_encoding, _from, state), do: {:reply, {:ok, state.encoding}, state}
    def handle_call(:sync_kind, _from, state), do: {:reply, :full, state}

    def handle_call(
          {:request_document, uri, buffer, snapshot, method, params, caller, ref},
          _from,
          state
        ) do
      workspace_baselines =
        Map.put(
          state.workspace_baselines,
          uri,
          Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)
        )

      Minga.LSP.Client.Metadata.publish_open_documents(workspace_baselines)

      context = %Minga.LSP.DocumentContext{
        client: self(),
        buffer: buffer,
        uri: uri,
        buffer_file_path: snapshot.file_path,
        buffer_revision: snapshot.version,
        buffer_sequence: snapshot.sequence,
        lsp_version: 1,
        encoding: state.encoding,
        workspace_baselines: workspace_baselines
      }

      send(state.parent, {:lsp_request, method, params, caller, ref})
      send(state.parent, {:fenced_lsp_request, ref, snapshot})
      {:reply, {:ok, ref, context}, %{state | workspace_baselines: workspace_baselines}}
    end

    def handle_call(
          {:validate_document_version, _uri, wire_version, _buffer, _revision, _sequence},
          _from,
          state
        ) do
      reply =
        if state.valid_wire_version == wire_version, do: :ok, else: {:error, :version_mismatch}

      {:reply, reply, state}
    end

    def handle_call({:merge_open_documents, docs}, _from, state) do
      workspace_baselines = Map.merge(state.workspace_baselines, docs)
      Minga.LSP.Client.Metadata.publish_open_documents(workspace_baselines)
      {:reply, :ok, %{state | workspace_baselines: workspace_baselines}}
    end

    def handle_call(_other, _from, state), do: {:reply, :ok, state}

    @impl true
    def handle_cast({:cancel_request, ref}, state) do
      send(state.parent, {:lsp_cancel, ref})
      {:noreply, state}
    end

    def handle_cast({:async_request, method, params, caller, ref}, state) do
      send(state.parent, {:lsp_request, method, params, caller, ref})
      {:noreply, state}
    end

    def handle_cast(
          {:request_document_async, uri, buffer, snapshot, method, params, caller, ref},
          state
        ) do
      workspace_baselines =
        Map.put(
          state.workspace_baselines,
          uri,
          Minga.LSP.Client.OpenDocument.open(uri, buffer, snapshot)
        )

      Minga.LSP.Client.Metadata.publish_open_documents(workspace_baselines)

      context = %Minga.LSP.DocumentContext{
        client: self(),
        buffer: buffer,
        uri: uri,
        buffer_file_path: snapshot.file_path,
        buffer_revision: snapshot.version,
        buffer_sequence: snapshot.sequence,
        lsp_version: 1,
        encoding: state.encoding,
        workspace_baselines: workspace_baselines
      }

      send(caller, {:lsp_document_admitted, ref, context})
      send(state.parent, {:lsp_request, method, params, caller, ref})
      send(state.parent, {:fenced_lsp_request, ref, snapshot})
      {:noreply, %{state | workspace_baselines: workspace_baselines}}
    end

    def handle_cast(_other, state), do: {:noreply, state}
  end

  defp start_fake_lsp_client(
         valid_wire_version \\ 1,
         workspace_baselines \\ %{},
         encoding \\ :utf16
       ) do
    start_supervised!(
      {FakeLspClient, {self(), valid_wire_version, workspace_baselines, encoding}},
      id: {:fake_lsp_client, make_ref()}
    )
  end

  defp assert_no_execute_command(client) do
    # The client reports requests while handling their casts. This call is ordered after those casts.
    _ = Call.state(client)
    refute_received {:lsp_request, "workspace/executeCommand", _params, _caller, _ref}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
