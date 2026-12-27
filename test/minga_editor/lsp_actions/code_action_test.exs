defmodule MingaEditor.LspActions.CodeActionTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.LSP.SyncServer
  alias Minga.Mode.VisualState
  alias Minga.Test.ParserQueryFixture
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.LspActions
  alias MingaEditor.ModeTransitions
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.UI.Picker.CodeActionSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.VimState

  @sync __MODULE__.Sync
  @sync_table __MODULE__.SyncTable

  setup_all do
    WorkspaceLsp.start_private!(__MODULE__, @sync, @sync_table)
  end

  defp stub_state do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %SessionState{},
      appearance: %MingaEditor.State.Appearance{
        theme: MingaEditor.UI.Theme.get!(:catppuccin_frappe)
      }
    }
  end

  describe "code_action/1 request admission" do
    @describetag :tmp_dir
    @source "é😀source\r\n😀éanchor\r\n"

    setup %{tmp_dir: dir} = tags do
      path = Path.join(dir, "actions.txt")
      File.write!(path, @source)
      buffer = start_supervised!({Buffer, file_path: path, content: @source})
      :ok = Buffer.move_to(buffer, {0, 6})

      :ok =
        WorkspaceLsp.attach(
          @sync_table,
          buffer,
          Map.get(tags, :encoding, :utf16),
          Map.get(tags, :capabilities, %{})
        )

      state = stub_state()
      workspace = %{state.workspace | buffers: %Buffers{active: buffer, list: [buffer]}}
      lsp = LSPState.new(sync_server: @sync, sync_table: @sync_table)
      %{state: %{state | workspace: workspace, lsp: lsp}, buffer: buffer, path: path}
    end

    test "sends the encoded cursor as a point range outside visual mode", ctx do
      _state = LspActions.code_action(ctx.state)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 3},
                          "end" => %{"line" => 0, "character" => 3}
                        }
                      }, _ref}
    end

    @tag encoding: :utf8
    test "uses negotiated rather than fallback character encoding", ctx do
      LspActions.code_action(ctx.state)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 6},
                          "end" => %{"line" => 0, "character" => 6}
                        }
                      }, _ref}
    end

    @tag encoding: :initializing
    test "does not send a code action before the client negotiates its encoding", ctx do
      state = LspActions.code_action(ctx.state)

      refute_received {:workspace_lsp_request, "textDocument/codeAction", _, _}
      assert NoticeWorkflow.message(state) == "Language server is not ready"
    end

    test "sends both captured UTF-16 endpoints of a backwards visual range and offers the result",
         ctx do
      state = visual(ctx.state, {1, 4})
      :ok = WorkspaceLsp.queue_after_capture(ctx.buffer, [{:move_to, {1, 0}}])
      state = LspActions.code_action(state)
      uri = SyncServer.path_to_uri(ctx.path)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "textDocument" => %{"uri" => ^uri},
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 3},
                          "end" => %{"line" => 1, "character" => 3}
                        }
                      }, ref}

      state = receive_admission(state, ref)
      assert Buffer.cursor(ctx.buffer) == {1, 0}
      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action()]}})

      assert {:picker, _} = Runtime.state(state.shell_runtime).modal

      assert [%{label: "Fix source"}] =
               CodeActionSource.candidates(Context.from_editor_state(state))
    end

    test "requests and offers a code action for a selection left by :normal", ctx do
      state = BufferManagement.execute_ex_command(ctx.state, {:normal, :cursor, "V"}, nil)
      state = LspActions.code_action(state)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 0},
                          "end" => %{"line" => 1, "character" => 0}
                        }
                      }, ref}

      state = receive_admission(state, ref)
      {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action()]}})

      assert [%{label: "Fix source"}] =
               CodeActionSource.candidates(Context.from_editor_state(state))
    end

    test "maps visual endpoints across a bare CR and CRLF", ctx do
      :ok = Buffer.replace_content(ctx.buffer, "é😀\r\n😀\ré\n")
      :ok = Buffer.move_to(ctx.buffer, {0, 6})

      _state = LspActions.code_action(visual(ctx.state, {1, 7}))

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 3},
                          "end" => %{"line" => 3, "character" => 0}
                        }
                      }, _ref}
    end

    test "a single selected grapheme is not sent as an empty range", ctx do
      :ok = Buffer.move_to(ctx.buffer, {0, 2})
      _state = LspActions.code_action(visual(ctx.state, {0, 2}))

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 1},
                          "end" => %{"line" => 0, "character" => 3}
                        }
                      }, _ref}
    end

    test "linewise Visual sends complete rows rather than the two caret columns", ctx do
      state = visual(ctx.state, {0, 2}, :line)
      _state = LspActions.code_action(state)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 0},
                          "end" => %{"line" => 1, "character" => 0}
                        }
                      }, _ref}
    end

    test "rejects a visual anchor deleted before the command first reads the buffer", ctx do
      state = visual(ctx.state, {1, 4})
      :ok = Buffer.replace_content(ctx.buffer, "only one row", :agent)

      state = LspActions.code_action(state)

      refute_received {:workspace_lsp_request, "textDocument/codeAction", _, _}

      assert NoticeWorkflow.message(state) ==
               "Code action request rejected because the document changed"

      assert Runtime.state(state.shell_runtime).modal == :none
    end

    test "does not request or offer visual actions after undo reuses the captured version", ctx do
      state = visual(ctx.state, {1, 4})
      {path, version, sequence} = Buffer.file_sync_revision(ctx.buffer)
      :ok = WorkspaceLsp.restore_after_capture(ctx.buffer, {0, 6})

      state = LspActions.code_action(state)
      assert_receive {:lsp_response, _, {:error, :stale_document}} = rejection
      {state, _effects} = LspEventHandler.handle(state, rejection)

      assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(ctx.buffer)
      assert restored_sequence > sequence
      refute_received {:workspace_lsp_request, "textDocument/codeAction", _, _}

      assert NoticeWorkflow.message(state) ==
               "Code action request rejected because the document changed"

      assert Runtime.state(state.shell_runtime).modal == :none
      assert Buffer.content(ctx.buffer) == @source
      assert File.read!(ctx.path) == @source
    end

    test "does not combine the old revision with a cursor restored by an edit", ctx do
      :ok = Buffer.move_to(ctx.buffer, {0, 0})
      state = LspActions.code_action(ctx.state)
      assert_receive {:workspace_lsp_request, "textDocument/codeAction", _params, ref}

      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      :ok = WorkspaceLsp.queue_after_capture(ctx.buffer, [{:replace_content, "x", :agent}])

      state = receive_admission(state, ref)
      {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action()]}})

      assert Buffer.cursor(ctx.buffer) == {0, 0}
      assert Buffer.content(ctx.buffer) == "x"
      assert Runtime.state(state.shell_runtime).modal == :none
    end

    test "ignores a held code-action reply after the admitted version is reused", ctx do
      state = LspActions.code_action(ctx.state)
      assert_receive {:workspace_lsp_request, "textDocument/codeAction", _params, ref}
      state = receive_admission(state, ref)
      {path, version, sequence} = Buffer.file_sync_revision(ctx.buffer)

      :ok = Buffer.insert_text(ctx.buffer, "x")
      :ok = Buffer.undo(ctx.buffer)
      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(ctx.buffer)
      assert restored_sequence > sequence

      {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, [action()]}})

      assert Runtime.state(state.shell_runtime).modal == :none
      assert Buffer.content(ctx.buffer) == @source
      assert File.read!(ctx.path) == @source
    end

    @tag capabilities: %{"selectionRangeProvider" => true}
    test "code_action succeeds from an LSP selection_range selection and rejects after an edit",
         ctx do
      :ok = Buffer.move_to(ctx.buffer, {1, 4})
      state = LspActions.selection_expand(ctx.state)
      assert_receive {:workspace_lsp_request, "textDocument/selectionRange", _params, sel_ref}

      range = %{
        "range" => %{
          "start" => %{"line" => 1, "character" => 0},
          "end" => %{"line" => 1, "character" => 4}
        }
      }

      state = receive_admission(state, sel_ref)

      {selected, _effects} =
        LspEventHandler.handle(state, {:lsp_response, sel_ref, {:ok, [range]}})

      assert selected.workspace.editing.mode == :visual

      assert selected.workspace.editing.mode_state.anchor_source ==
               {ctx.buffer, Buffer.file_sync_revision(ctx.buffer)}

      _requested = LspActions.code_action(selected)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 1, "character" => 0},
                          "end" => %{"line" => 1, "character" => 4}
                        }
                      }, _ref}

      :ok = Buffer.insert_text(ctx.buffer, "x")
      rejected = LspActions.code_action(selected)

      refute_received {:workspace_lsp_request, "textDocument/codeAction", _, _}

      assert NoticeWorkflow.message(rejected) ==
               "Code action request rejected because the document changed"
    end

    test "code_action succeeds from a syntax_selection expand fallback and rejects after an edit",
         ctx do
      :ok = Buffer.move_to(ctx.buffer, {1, 4})
      parser = start_supervised!({ParserQueryFixture, self()})
      state = %{ctx.state | parser: %{ctx.state.parser | parser_manager: parser}}

      waiting =
        Ordered.admit(state, {:execute_command, "selection_expand"}, fn _, current ->
          LspActions.selection_expand(current)
        end)

      assert_receive {:parser_query, reply, buffer, _, {:ancestor_chain, {1, 4}}, _}
      assert buffer == ctx.buffer
      GenServer.reply(reply, {:ok, [{1, 0, 1, 7}]})

      {:handled, selected} = next_parser_reply(waiting)
      assert selected.workspace.editing.mode == :visual

      assert selected.workspace.editing.mode_state.anchor_source ==
               {ctx.buffer, Buffer.file_sync_revision(ctx.buffer)}

      _requested = LspActions.code_action(selected)

      assert_receive {:workspace_lsp_request, "textDocument/codeAction",
                      %{
                        "range" => %{
                          "start" => %{"line" => 1, "character" => 0},
                          "end" => %{"line" => 1, "character" => 4}
                        }
                      }, _ref}

      :ok = Buffer.insert_text(ctx.buffer, "x")
      rejected = LspActions.code_action(selected)

      refute_received {:workspace_lsp_request, "textDocument/codeAction", _, _}

      assert NoticeWorkflow.message(rejected) ==
               "Code action request rejected because the document changed"
    end
  end

  @spec receive_admission(EditorState.t(), reference()) :: EditorState.t()
  defp receive_admission(state, ref) do
    assert_receive {:lsp_document_admitted, ^ref, _context} = message
    {state, _effects} = LspEventHandler.handle(state, message)
    state
  end

  defp next_parser_reply(state) do
    receive do
      msg ->
        case ParserQuery.response(state, msg) do
          {:handled, next_state} -> {:handled, next_state}
          :unrelated -> next_parser_reply(state)
        end
    after
      5_000 -> flunk("expected parser query reply")
    end
  end

  @spec visual(EditorState.t(), Buffer.Document.position(), VisualState.selection_type()) ::
          EditorState.t()
  defp visual(state, anchor, type \\ :char) do
    buffer = state.workspace.buffers.active
    cursor = Buffer.cursor(buffer)
    :ok = Buffer.move_to(buffer, anchor)
    mode = ModeTransitions.adjust(%VisualState{visual_type: type}, :normal, :visual, state)
    :ok = Buffer.move_to(buffer, cursor)
    editing = VimState.transition(state.workspace.editing, :visual, mode)
    %{state | workspace: SessionState.set_editing(state.workspace, editing)}
  end

  @spec action() :: map()
  defp action, do: %{"title" => "Fix source"}

  describe "handle_code_action_response/2" do
    test "error shows an error card" do
      state = LspActions.handle_code_action_response(stub_state(), {:error, "timeout"})

      assert %{title: "Code action request failed"} =
               MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
    end

    test "no code actions answer in the echo line and name the next step, opening nothing" do
      for result <- [nil, []] do
        state = LspActions.handle_code_action_response(stub_state(), {:ok, result})
        notice = state.shell_runtime.state.notice

        assert notice.message == "No code actions here"
        assert [%{id: "inline_ask", key: "SPC a ?", label: "ask Minga"}] = notice.actions
        assert state.shell_runtime.state.modal == :none
      end
    end

    test "actions with non-empty list opens picker" do
      # The handler calls PickerUI.open, which needs a full state.
      # We verify the handler doesn't crash and doesn't set an error message.
      actions = [
        %{"title" => "Add alias", "kind" => "quickfix"},
        %{"title" => "Extract function", "kind" => "refactor.extract"}
      ]

      result = LspActions.handle_code_action_response(stub_state(), {:ok, actions})

      # When PickerUI.open succeeds, the picker is active in the modal.
      {:picker, %{picker_ui: picker_ui}} =
        MingaEditor.Shell.Runtime.state(result.shell_runtime).modal

      assert picker_ui.source == MingaEditor.UI.Picker.CodeActionSource
    end

    test "CodeActionSource groups by kind, uses preferred chip, and declares apply verb" do
      assert CodeActionSource.row_layout() == :inline
      assert CodeActionSource.label_style() == :proportional
      assert CodeActionSource.placeholder() == "Filter actions…"
      assert CodeActionSource.confirm_word() == "apply"

      actions = [
        %{"title" => "Organize aliases", "kind" => "source.organizeImports"},
        %{"title" => "Extract helper", "kind" => "refactor.extract"},
        %{"title" => "Prefix unused _", "kind" => "quickfix"},
        %{"title" => "Alias Minga.Buffer", "kind" => "quickfix", "isPreferred" => true}
      ]

      ctx = Context.from_editor_state(stub_state(), %{actions: actions})
      items = CodeActionSource.candidates(ctx)

      assert Enum.map(items, & &1.group) == ["Quick Fixes", "Quick Fixes", "Refactor", "Source"]

      assert Enum.map(items, & &1.label) == [
               "Prefix unused _",
               "Alias Minga.Buffer",
               "Extract helper",
               "Organize aliases"
             ]

      assert Enum.all?(items, &(&1.description == ""))
      assert hd(items).status == nil

      assert Enum.at(items, 1).status ==
               MingaEditor.UI.Picker.Item.Status.new(:ready, "preferred")
    end
  end
end
