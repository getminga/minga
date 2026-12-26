defmodule MingaEditor.LspActions.RenameTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Command.Parser
  alias Minga.LSP.SyncServer
  alias Minga.Mode.CommandState
  alias Minga.Test.WorkspaceLsp
  alias MingaEditor.Editing
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.KeyDispatch
  alias MingaEditor.LspActions
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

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

  describe "handle_rename_response/3" do
    @tag :tmp_dir
    test "a rename for a spaced filename does not edit the literal percent-spelled sibling", %{
      tmp_dir: dir
    } do
      dir = Path.expand(dir)
      path = Path.join(dir, "my notes.ex")
      sibling = Path.join(dir, "my%20notes.ex")
      File.write!(path, "old name")
      File.write!(sibling, "old sibling")
      state = file_state(path)
      other = file_state(sibling).workspace.buffers.active
      uri = "file://" <> URI.encode(dir) <> "/my%20notes.ex"
      edit = %{"changes" => %{uri => [text_edit(0, 0, 0, 3, "new")]}}

      assert {:ok, result, _} = LspActions.apply_workspace_edit_result(state, edit, "Rename")
      assert BufferProcess.content(result.workspace.buffers.active) == "new name"
      assert BufferProcess.content(other) == "old sibling"
      assert SyncServer.path_to_uri(path) == uri
      assert SyncServer.path_to_uri(sibling) == "file://" <> URI.encode(dir) <> "/my%2520notes.ex"
    end

    test "applies exclusive LSP ranges without consuming adjacent text" do
      cases = [
        {"abc!", text_edit(0, 1, 0, 2, "Z"), "aZc!"},
        {"abc!", text_edit(0, 1, 0, 1, "Z"), "aZbc!"},
        {"é foo!", text_edit(0, 2, 0, 5, "bar"), "é bar!"}
      ]

      for {content, edit, expected} <- cases do
        path =
          Path.join(System.tmp_dir!(), "exact-rename-#{System.unique_integer([:positive])}.ex")

        File.write!(path, content)
        on_exit(fn -> File.rm(path) end)
        state = file_state(path, content)

        assert {:ok, result, _message} =
                 LspActions.apply_workspace_edit_result(
                   state,
                   %{"changes" => %{SyncServer.path_to_uri(path) => [edit]}},
                   "Rename"
                 )

        assert Minga.Buffer.content(result.workspace.buffers.active) == expected
      end
    end

    test "applies workspace edits and finishes the correlated identity successfully" do
      path =
        Path.join(System.tmp_dir!(), "rename-feedback-#{System.unique_integer([:positive])}.ex")

      File.write!(path, "old_name\n")
      on_exit(fn -> File.rm(path) end)

      state = file_state(path)

      {operation_feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_rename,
          "lsp:rename:" <> path,
          "Renaming...",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
      }

      edit = %{
        "changes" => %{
          "file://#{path}" => [
            %{
              "range" => %{
                "start" => %{"line" => 0, "character" => 0},
                "end" => %{"line" => 0, "character" => 8}
              },
              "newText" => "new_name"
            }
          ]
        }
      }

      state = LspActions.handle_rename_response(state, {:ok, edit}, operation.id)

      assert Minga.Buffer.content(state.workspace.buffers.active) == "new_name\n"
      assert OperationFeedback.selected(state.feedback.operation_feedback).status == :success

      assert OperationFeedback.selected(state.feedback.operation_feedback).message ==
               "Rename: applied 1 edit across 1 file"
    end

    test "empty TextDocumentEdit preserves buffer revision dirty state and undo history" do
      path = Path.join(System.tmp_dir!(), "empty-rename-#{System.unique_integer([:positive])}.ex")
      File.write!(path, "old_name\n")
      on_exit(fn -> File.rm(path) end)
      state = file_state(path)
      buffer = state.workspace.buffers.active
      version = BufferProcess.version(buffer)
      dirty? = BufferProcess.dirty?(buffer)
      undo_source = BufferProcess.last_undo_source(buffer)

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{"uri" => SyncServer.path_to_uri(path), "version" => nil},
            "edits" => []
          }
        ]
      }

      assert {:ok, result, "Rename: no edits to apply"} =
               LspActions.apply_workspace_edit_result(state, edit, "Rename")

      assert result.workspace.buffers.active == buffer
      assert Minga.Buffer.content(buffer) == "old_name\n"
      assert BufferProcess.version(buffer) == version
      assert BufferProcess.dirty?(buffer) == dirty?
      assert BufferProcess.last_undo_source(buffer) == undo_source
    end

    test "neutral empty documents do not inflate mixed workspace-edit counts or open buffers" do
      path = Path.join(System.tmp_dir!(), "mixed-rename-#{System.unique_integer([:positive])}.ex")

      empty_path =
        Path.join(System.tmp_dir!(), "mixed-empty-#{System.unique_integer([:positive])}.ex")

      File.write!(path, "old_name\n")
      File.write!(empty_path, "unchanged\n")
      on_exit(fn -> File.rm(path) end)
      on_exit(fn -> File.rm(empty_path) end)
      state = file_state(path)

      edit = %{
        "documentChanges" => [
          %{
            "textDocument" => %{"uri" => SyncServer.path_to_uri(path), "version" => nil},
            "edits" => rename_edit_for_range()
          },
          %{
            "textDocument" => %{"uri" => SyncServer.path_to_uri(empty_path), "version" => nil},
            "edits" => []
          }
        ]
      }

      assert {:ok, result, "Rename: applied 1 edit across 1 file"} =
               LspActions.apply_workspace_edit_result(state, edit, "Rename")

      assert Minga.Buffer.content(result.workspace.buffers.active) == "new_name\n"
      assert result.workspace.buffers.list == state.workspace.buffers.list
      assert File.read!(empty_path) == "unchanged\n"
      assert Minga.Buffer.pid_for_path(empty_path) == :not_found
    end

    test "error, no-result, and empty application outcomes finish one identity" do
      cases = [
        {{:error, "failed"}, :error, "Rename failed"},
        {{:error, :timeout}, :timeout, "Rename timed out"},
        {{:ok, nil}, :success, "Rename returned no edits"},
        {{:ok, %{}}, :success, "Rename: no edits to apply"}
      ]

      for {response, status, message} <- cases do
        {state, operation} = start_operation()
        state = LspActions.handle_rename_response(state, response, operation.id)
        selected = OperationFeedback.selected(state.feedback.operation_feedback)

        assert selected.id == operation.id
        assert selected.status == status
        assert selected.message == message
        assert state.shell_runtime.state.notice.message == nil
      end
    end

    test "a response for a replaced identity cannot apply workspace edits" do
      path = Path.join(System.tmp_dir!(), "stale-rename-#{System.unique_integer([:positive])}.ex")
      File.write!(path, "old_name\n")
      on_exit(fn -> File.rm(path) end)
      state = file_state(path)

      {old_feedback, old} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_rename,
          "lsp:rename:" <> path,
          "Renaming...",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, old_feedback)
      }

      {current_feedback, current} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_rename,
          "lsp:rename:" <> path,
          "Renaming again...",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, current_feedback)
      }

      result = LspActions.handle_rename_response(state, {:ok, rename_edit(path)}, old.id)

      assert result == state
      assert Minga.Buffer.content(result.workspace.buffers.active) == "old_name\n"
      assert OperationFeedback.selected(result.feedback.operation_feedback).id == current.id
      assert OperationFeedback.selected(result.feedback.operation_feedback).status == :pending
    end

    test "partial workspace edit application reports an error with applied and requested counts" do
      path =
        Path.join(System.tmp_dir!(), "partial-rename-#{System.unique_integer([:positive])}.ex")

      missing =
        Path.join(System.tmp_dir!(), "missing-rename-#{System.unique_integer([:positive])}.ex")

      File.write!(path, "old_name\n")
      on_exit(fn -> File.rm(path) end)
      state = file_state(path)

      {operation_feedback, operation} =
        OperationFeedback.start(
          state.feedback.operation_feedback,
          :lsp_rename,
          "lsp:rename:" <> path,
          "Renaming...",
          cancelable?: false
        )

      state = %{
        state
        | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
      }

      edit =
        rename_edit(path)
        |> put_in(["changes", "file://#{missing}"], rename_edit_for_range())

      result = LspActions.handle_rename_response(state, {:ok, edit}, operation.id)
      selected = OperationFeedback.selected(result.feedback.operation_feedback)

      assert Minga.Buffer.content(result.workspace.buffers.active) == "new_name\n"
      assert selected.status == :error
      assert selected.message =~ "Rename: applied 1 edit across 1 of 2 files"
      assert selected.message =~ "could not open buffer"
    end
  end

  describe "rename/2 request admission" do
    @describetag :tmp_dir
    @source "é😀old_name\n"

    setup %{tmp_dir: dir} = tags do
      path = Path.join(dir, "rename.txt")
      File.write!(path, @source)
      state = file_state(path, @source)
      buffer = state.workspace.buffers.active
      :ok = Buffer.move_to(buffer, {0, 6})
      :ok = WorkspaceLsp.attach(@sync_table, buffer, Map.get(tags, :encoding, :utf16))
      state = %{state | lsp: LSPState.new(sync_server: @sync, sync_table: @sync_table)}
      %{state: state, buffer: buffer, path: path, uri: SyncServer.path_to_uri(path)}
    end

    test "opens a prepared prompt from the exact encoded range and renames its target after cursor movement",
         ctx do
      :ok = Buffer.replace_content(ctx.buffer, "é😀old_name other\n")
      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      range = text_edit(0, 3, 0, 11, "")["range"]
      state = prepare_rename(ctx, {:ok, range})
      assert state.workspace.editing.mode == :command
      assert state.workspace.editing.mode_state.input == "rename old_name"

      :ok = Buffer.move_to(ctx.buffer, {0, 15})
      state = submit_command(state, "rename new_name")

      assert_receive {:workspace_lsp_request, "textDocument/rename",
                      %{"position" => %{"line" => 0, "character" => 3}, "newName" => "new_name"},
                      ref}

      {state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, request_rename_edit(ctx.uri)}})

      assert Buffer.content(ctx.buffer) == "é😀new_name other\n"
      assert %{status: :success} = OperationFeedback.selected(state.feedback.operation_feedback)
    end

    test "rejects a prepared rename after an external edit, while a directly typed rename is fresh",
         ctx do
      state = prepare_rename(ctx, {:ok, %{"placeholder" => "old_name"}})
      assert state.workspace.editing.mode_state.input == "rename old_name"

      :ok = Buffer.replace_content(ctx.buffer, "é😀bar\n", :agent)
      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      state = submit_command(state, "rename new_name")

      refute_received {:workspace_lsp_request, "textDocument/rename", _, _}
      assert_receive {:lsp_response, _, {:error, :stale_document}} = rejection
      {state, _effects} = LspEventHandler.handle(state, rejection)

      assert %{
               status: :error,
               message: "Rename request rejected because the document changed"
             } = OperationFeedback.selected(state.feedback.operation_feedback)

      assert Buffer.content(ctx.buffer) == "é😀bar\n"

      state = state |> KeyDispatch.handle_key(?:, 0) |> submit_command("rename baz")

      assert_receive {:workspace_lsp_request, "textDocument/rename",
                      %{"position" => %{"line" => 0, "character" => 3}, "newName" => "baz"}, ref}

      edit = %{"changes" => %{ctx.uri => [text_edit(0, 3, 0, 6, "baz")]}}
      LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})
      assert Buffer.content(ctx.buffer) == "é😀baz\n"
    end

    test "drops an async prepare result after the source revision changes", ctx do
      {state, worker, ref} = request_prepare_rename(ctx)
      :ok = Buffer.replace_content(ctx.buffer, "é😀bar\n", :agent)
      :ok = Buffer.move_to(ctx.buffer, {0, 6})

      state = receive_prepare_rename(state, worker, ref, {:ok, %{"placeholder" => "old_name"}})

      assert state.workspace.editing.mode == :normal
    end

    @tag encoding: :initializing
    test "rename and prepare rename refuse an unnegotiated client", ctx do
      for request <- [&LspActions.rename(&1, "new_name"), &LspActions.prepare_rename/1] do
        assert NoticeWorkflow.message(request.(ctx.state)) == "Language server is not ready"
      end

      refute_received {:workspace_lsp_request, _, _, _}
      refute_received {:workspace_lsp_async_request, _, _, _, _}
    end

    test "reports when a prepared rename has no valid target", ctx do
      for response <- [{:error, "invalid"}, {:ok, nil}] do
        state = prepare_rename(ctx, response)
        assert state.workspace.editing.mode == :normal
        assert state.shell_runtime.state.notice.message == "Cannot rename at this position"
      end
    end

    test "renames the captured symbol even when the cursor moves after capture", ctx do
      :ok = WorkspaceLsp.queue_after_capture(ctx.buffer, [{:move_to, {0, 0}}])

      state = LspActions.rename(ctx.state, "new_name")
      uri = ctx.uri

      assert_receive {:workspace_lsp_request, "textDocument/rename",
                      %{
                        "textDocument" => %{"uri" => ^uri},
                        "position" => %{"line" => 0, "character" => 3},
                        "newName" => "new_name"
                      }, ref}

      state = flush_lsp(state)
      assert Buffer.cursor(ctx.buffer) == {0, 0}

      {state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, request_rename_edit(uri)}})

      assert Buffer.content(ctx.buffer) == "é😀new_name\n"
      assert %{status: :success} = OperationFeedback.selected(state.feedback.operation_feedback)
    end

    test "requests and applies a mixed-ending rename to the symbol the cursor is on", ctx do
      :ok = Buffer.replace_content(ctx.buffer, "a\rb\ncat\n")
      :ok = Buffer.move_to(ctx.buffer, {1, 0})
      state = LspActions.rename(ctx.state, "dog")

      assert_receive {:workspace_lsp_request, "textDocument/rename",
                      %{"position" => %{"line" => line, "character" => col}, "newName" => "dog"},
                      ref}

      edit = %{"changes" => %{ctx.uri => [text_edit(line, col, line, col + 3, "dog")]}}
      {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edit}})

      assert {line, col} == {2, 0}
      assert Buffer.content(ctx.buffer) == "a\rb\ndog\n"
      assert %{status: :success} = OperationFeedback.selected(state.feedback.operation_feedback)
    end

    test "clamps a UTF-16 caret inside CRLF and treats a bare CR at EOF as a line break", ctx do
      assert_rename_line_endings(ctx, 3)
    end

    @tag encoding: :utf8
    test "clamps a UTF-8 caret inside CRLF and treats a bare CR at EOF as a line break", ctx do
      assert_rename_line_endings(ctx, 6)
    end

    test "does not send a rename after an edit and undo reuse the captured version", ctx do
      {path, version, sequence} = Buffer.file_sync_revision(ctx.buffer)
      :ok = WorkspaceLsp.restore_after_capture(ctx.buffer, {0, 6})

      state = LspActions.rename(ctx.state, "new_name")
      assert_receive {:lsp_response, _, {:error, :stale_document}} = rejection
      {state, _effects} = LspEventHandler.handle(state, rejection)

      assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(ctx.buffer)
      assert restored_sequence > sequence
      refute_received {:workspace_lsp_request, "textDocument/rename", _, _}

      assert %{
               status: :error,
               message: "Rename request rejected because the document changed"
             } = OperationFeedback.selected(state.feedback.operation_feedback)

      assert Buffer.content(ctx.buffer) == @source
      assert File.read!(ctx.path) == @source
    end

    test "ignores a held rename reply after the admitted version is reused", ctx do
      state = LspActions.rename(ctx.state, "new_name")
      assert_receive {:workspace_lsp_request, "textDocument/rename", _params, ref}
      state = flush_lsp(state)
      {path, version, sequence} = Buffer.file_sync_revision(ctx.buffer)

      :ok = Buffer.insert_text(ctx.buffer, "x")
      :ok = Buffer.undo(ctx.buffer)
      assert {^path, ^version, restored_sequence} = Buffer.file_sync_revision(ctx.buffer)
      assert restored_sequence > sequence

      {state, _effects} =
        LspEventHandler.handle(state, {:lsp_response, ref, {:ok, request_rename_edit(ctx.uri)}})

      assert %{
               status: :stale,
               message: "Rename response ignored after source document changed"
             } = OperationFeedback.selected(state.feedback.operation_feedback)

      assert Buffer.content(ctx.buffer) == @source
      assert File.read!(ctx.path) == @source
    end
  end

  defp assert_rename_line_endings(ctx, end_of_line) do
    for {content, line, character} <- [{"é😀\n", 0, end_of_line}, {"é😀", 1, 0}] do
      :ok = Buffer.replace_content(ctx.buffer, content)
      :ok = Buffer.move_to(ctx.buffer, {0, 6})
      :ok = Buffer.insert_text(ctx.buffer, "\r")
      assert Buffer.cursor(ctx.buffer) == {0, 7}

      LspActions.rename(ctx.state, "new_name")

      assert_receive {:workspace_lsp_request, "textDocument/rename",
                      %{"position" => %{"line" => ^line, "character" => ^character}}, _ref}
    end
  end

  defp prepare_rename(ctx, response) do
    {state, worker, ref} = request_prepare_rename(ctx)
    receive_prepare_rename(state, worker, ref, response)
  end

  defp request_prepare_rename(ctx) do
    state = LspActions.prepare_rename(ctx.state)

    assert_receive {:workspace_lsp_async_request, "textDocument/prepareRename",
                    %{"position" => %{"line" => 0, "character" => 3}}, worker, ref}

    {state, worker, ref}
  end

  defp receive_prepare_rename(state, worker, ref, response) do
    send(worker, {:lsp_response, ref, response})
    assert_receive {:lsp_response, ^ref, ^response} = reply
    {state, _effects} = LspEventHandler.handle(state, reply)
    state
  end

  defp submit_command(state, input) do
    state
    |> Editing.update_mode_state(&CommandState.replace_input(&1, input))
    |> KeyDispatch.handle_key(13, 0)
  end

  @spec flush_lsp(EditorState.t()) :: EditorState.t()
  defp flush_lsp(state) do
    receive do
      {:lsp_document_admitted, _ref, _context} = msg ->
        {state, _effects} = LspEventHandler.handle(state, msg)
        flush_lsp(state)
    after
      200 -> state
    end
  end

  @spec request_rename_edit(String.t()) :: map()
  defp request_rename_edit(uri),
    do: %{"changes" => %{uri => [text_edit(0, 3, 0, 11, "new_name")]}}

  describe "rename command parser" do
    test "parses and trims rename commands" do
      assert {:rename, "new_name"} = Parser.parse("rename new_name")
      assert {:rename, "new_name"} = Parser.parse("rename   new_name  ")
    end
  end

  @spec rename_edit(String.t()) :: map()
  defp rename_edit(path) do
    %{"changes" => %{"file://#{path}" => rename_edit_for_range()}}
  end

  @spec rename_edit_for_range() :: [map()]
  defp rename_edit_for_range do
    [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 8}
        },
        "newText" => "new_name"
      }
    ]
  end

  @spec file_state(String.t(), String.t()) :: EditorState.t()
  defp file_state(path, content \\ "old_name\n") do
    buffer =
      start_supervised!({BufferProcess, file_path: path, content: content},
        id: {:rename_buffer, make_ref()}
      )

    workspace = %SessionState{
      buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buffer, 40, 120)},
        active: 1,
        next_id: 2
      }
    }

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: workspace
    }
  end

  @spec text_edit(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) :: map()
  defp text_edit(start_line, start_character, end_line, end_character, new_text) do
    %{
      "range" => %{
        "start" => %{"line" => start_line, "character" => start_character},
        "end" => %{"line" => end_line, "character" => end_character}
      },
      "newText" => new_text
    }
  end

  @spec start_operation() :: {EditorState.t(), MingaEditor.State.Operation.t()}
  defp start_operation do
    state = stub_state()

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :lsp_rename,
        "lsp:rename:file.ex",
        "Renaming...",
        cancelable?: false
      )

    {%{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)},
     operation}
  end
end
