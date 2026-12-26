defmodule MingaEditor.Commands.FormattingLSPTest do
  @moduledoc "LSP formatting dispatch, replacement, and lifecycle ownership tests."

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  test "dispatch returns while the server remains stalled" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)

    new_state = Formatting.format_buffer(state)

    assert_receive {:format_request, ref, caller}
    assert is_pid(caller)
    assert {:ok, operation} = LSPState.fetch_format(new_state.lsp, ref)
    assert operation.buffer == buffer
    assert operation.identity == Minga.Buffer.file_sync_revision(buffer)
    assert operation.encoding == :utf16
  end

  test "a language server's formatting edits are recorded under the formatter source" do
    buffer = start_supervised!({BufferProcess, content: "a(x,y)\n"}, id: make_ref())

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 4},
          "end" => %{"line" => 0, "character" => 4}
        },
        "newText" => " "
      }
    ]

    assert {:ok, committed_identity} =
             Formatting.apply_lsp_edits(
               buffer,
               edits,
               BufferProcess.file_sync_revision(buffer),
               :utf8
             )

    assert BufferProcess.content(buffer) == "a(x, y)\n"
    assert committed_identity == BufferProcess.file_sync_revision(buffer)
    assert BufferProcess.last_undo_source(buffer) == :formatter
  end

  test "format_for_save tracks continuation" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}

    assert {:pending, new_state} = Formatting.format_for_save(state, buffer, continuation)

    assert_receive {:format_request, ref, worker}
    assert is_pid(worker)
    assert {:ok, operation} = LSPState.fetch_format(new_state.lsp, ref)
    assert operation.continuation == continuation
  end

  test "format_for_save rejects stale save continuation before sending an LSP request" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    version = Minga.Buffer.version(buffer)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}
    :ok = Minga.Buffer.insert_text(buffer, "new ")

    assert {:rejected, state} = Formatting.format_for_save(state, buffer, continuation)
    refute_received {:format_request, _, _}
    assert LSPState.newest_format(state.lsp) == nil
    assert Minga.Buffer.version(buffer) > version
    assert Minga.Buffer.content(buffer) == "new hello\n"
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "an unchanged formatting response saves the dirty buffer at the admitted path" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    :ok = BufferProcess.insert_text(buffer, "new ")
    continuation = {:save_after_format, buffer, BufferProcess.file_sync_revision(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}
    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

    assert File.read!(path) == "new hello\n"
    refute BufferProcess.dirty?(buffer)
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"
  end

  for {description, edits} <- [
        {"edits",
         [
           %{
             "range" => %{
               "start" => %{"line" => 0, "character" => 0},
               "end" => %{"line" => 0, "character" => 3}
             },
             "newText" => "OLD"
           }
         ]},
        {"no edits", []},
        {"timeout fallback", :timeout}
      ] do
    test "retargeting a file while format-on-save is pending rejects #{description}" do
      state = base_state("hello\n")
      buffer = state.workspace.buffers.active
      path = BufferProcess.file_path(buffer)
      new_path = path <> ".renamed"
      on_exit(fn -> File.rm(new_path) end)
      client = fake_client(self())
      register_client(buffer, client)

      :ok = BufferProcess.insert_text(buffer, "new ")
      version = BufferProcess.version(buffer)
      continuation = {:save_after_format, buffer, BufferProcess.file_sync_revision(buffer), :save}
      assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
      assert_receive {:format_request, ref, _caller}
      state = admit_format(state, ref)

      File.rename!(path, new_path)
      assert :ok = Minga.Buffer.retarget_path(buffer, new_path)
      assert BufferProcess.file_path(buffer) == Path.expand(new_path)
      assert BufferProcess.version(buffer) == version
      assert BufferProcess.content(buffer) == "new hello\n"

      message =
        case unquote(Macro.escape(edits)) do
          :timeout -> {:lsp_format_timeout, ref}
          returned_edits -> {:lsp_response, ref, {:ok, returned_edits}}
        end

      {state, _effects} = LspEventHandler.handle(state, message)

      assert BufferProcess.content(buffer) == "new hello\n"
      assert File.read!(new_path) == "hello\n"
      assert BufferProcess.dirty?(buffer)
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Save skipped"
    end
  end

  for {description, reply} <- [
        edits:
          {:ok,
           [
             %{
               "range" => %{
                 "start" => %{"line" => 0, "character" => 0},
                 "end" => %{"line" => 0, "character" => 5}
               },
               "newText" => "formatted"
             }
           ]},
        request_failed: {:error, :request_failed}
      ] do
    test "format-on-save skips #{description} while Reject owns the writer" do
      state = base_state("hello\n")
      buffer = state.workspace.buffers.active
      path = BufferProcess.file_path(buffer)
      assert {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
      assert :ok = BufferProcess.insert_text(buffer, "unsaved ")
      identity = BufferProcess.file_sync_revision(buffer)
      client = fake_client(self())
      register_client(buffer, client)
      continuation = {:save_after_format, buffer, identity, :save}

      assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
      assert_receive {:format_request, ref, _caller}
      state = admit_format(state, ref)
      state = EditorState.reserve_review_writer(state, make_ref(), %{buffer => path})

      # A real Reject can be inside a write. A reply must not call into its parked Buffer.
      :ok = :sys.suspend(buffer, Minga.Test.Call.timeout())

      settled =
        try do
          {settled, _effects} =
            LspEventHandler.handle(state, {:lsp_response, ref, unquote(Macro.escape(reply))})

          settled
        after
          :ok = :sys.resume(buffer, Minga.Test.Call.timeout())
        end

      assert LSPState.fetch_format(settled.lsp, ref) == :error
      assert NoticeWorkflow.message(settled) =~ "Save skipped"
      assert File.read!(path) == "hello\n"
      assert BufferProcess.content(buffer) == "unsaved hello\n"
    end
  end

  test "format-on-save rejects responses across repeated reloads and then saves a current response" do
    state = base_state("before\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    assert :ok = BufferProcess.move_to(buffer, {0, 3})
    requested_version = BufferProcess.version(buffer)
    assert requested_version == 0
    continuation = {:save_after_format, buffer, BufferProcess.file_sync_revision(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, version_zero_ref, _caller}
    assert {:ok, version_zero_operation} = LSPState.fetch_format(state.lsp, version_zero_ref)
    assert elem(version_zero_operation.identity, 1) == 0

    File.write!(path, "reloaded one\n")
    assert :ok = BufferProcess.reload(buffer)
    first_reload_version = BufferProcess.version(buffer)
    assert first_reload_version > requested_version
    assert BufferProcess.content(buffer) == "reloaded one\n"
    refute BufferProcess.dirty?(buffer)
    before_version_zero_response = buffer_snapshot(buffer)

    stale_edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 6}
        },
        "newText" => "STALE"
      }
    ]

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, version_zero_ref, {:ok, stale_edits}})

    assert buffer_snapshot(buffer) == before_version_zero_response
    assert File.read!(path) == "reloaded one\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"

    repeated_reload_continuation =
      {:save_after_format, buffer, BufferProcess.file_sync_revision(buffer), :save}

    assert {:pending, state} =
             Formatting.format_for_save(state, buffer, repeated_reload_continuation)

    assert_receive {:format_request, repeated_reload_ref, _caller}

    assert {:ok, repeated_reload_operation} =
             LSPState.fetch_format(state.lsp, repeated_reload_ref)

    assert elem(repeated_reload_operation.identity, 1) == first_reload_version
    assert first_reload_version > 0

    File.write!(path, "reloaded twice\n")
    assert :ok = BufferProcess.reload(buffer)
    second_reload_version = BufferProcess.version(buffer)
    assert second_reload_version > first_reload_version
    before_repeated_reload_response = buffer_snapshot(buffer)

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, repeated_reload_ref, {:ok, stale_edits}})

    assert buffer_snapshot(buffer) == before_repeated_reload_response
    assert File.read!(path) == "reloaded twice\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"

    current_snapshot = BufferProcess.file_sync_revision(buffer)
    current_continuation = {:save_after_format, buffer, current_snapshot, :save}
    assert {:pending, state} = Formatting.format_for_save(state, buffer, current_continuation)
    assert_receive {:format_request, current_ref, _caller}

    current_edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 14}
        },
        "newText" => "CURRENT"
      }
    ]

    {state, _effects} =
      LspEventHandler.handle(state, {:lsp_response, current_ref, {:ok, current_edits}})

    assert BufferProcess.content(buffer) == "CURRENT\n"
    assert File.read!(path) == "CURRENT\n"
    refute BufferProcess.dirty?(buffer)
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"

    assert :ok = BufferProcess.undo(buffer)
    assert BufferProcess.content(buffer) == "reloaded twice\n"
    assert BufferProcess.dirty?(buffer)
    assert :ok = BufferProcess.redo(buffer)
    assert BufferProcess.content(buffer) == "CURRENT\n"
    refute BufferProcess.dirty?(buffer)
  end

  test "an unchanged LSP format-on-save reply rejects edit+undo that aliases Buffer.version" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    :ok = BufferProcess.insert_text(buffer, "keep ")
    :ok = BufferProcess.break_undo_coalescing(buffer)
    {_, version, seq0} = snapshot = BufferProcess.file_sync_revision(buffer)
    continuation = {:save_after_format, buffer, snapshot, :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}

    :ok = BufferProcess.insert_text(buffer, "temp ")
    :ok = BufferProcess.undo(buffer)
    assert {^version, seq_after} = BufferProcess.sync_revision(buffer)
    assert seq_after > seq0

    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

    assert File.read!(path) == "hello\n"
    assert BufferProcess.dirty?(buffer)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "format save timeout rejects an edit after save intent capture" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}
    state = admit_format(state, ref)

    Minga.Buffer.insert_text(buffer, "new ")
    {state, _effects} = LspEventHandler.handle(state, {:lsp_format_timeout, ref})

    assert Minga.Buffer.content(buffer) == "new hello\n"
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "superseded LSP save continuation does not persist later content" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, first_ref, _caller}
    Minga.Buffer.insert_text(buffer, "new ")

    state = Formatting.format_buffer(state)

    assert_receive {:cancel_request, ^first_ref}
    assert_receive {:format_request, second_ref, _caller}
    refute LSPState.format_active?(state.lsp, first_ref)
    assert LSPState.format_active?(state.lsp, second_ref)
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "explicit LSP format cancel terminalizes save continuation" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}

    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, _caller}
    Minga.Buffer.insert_text(buffer, "new ")

    assert {:canceled, state} = Formatting.cancel_pending_format(state)

    assert_receive {:cancel_request, ^ref}
    refute LSPState.format_active?(state.lsp, ref)
    assert File.read!(Minga.Buffer.file_path(buffer)) == "hello\n"

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Save skipped: buffer changed during formatting"
  end

  test "format save continuation uses negotiated encoding" do
    state = base_state("a😀b\n")
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)
    continuation = {:save_after_format, buffer, Minga.Buffer.file_sync_revision(buffer), :save}
    assert {:pending, state} = Formatting.format_for_save(state, buffer, continuation)
    assert_receive {:format_request, ref, worker}
    assert is_pid(worker)

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 3},
          "end" => %{"line" => 0, "character" => 4}
        },
        "newText" => "B"
      }
    ]

    {state, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, edits}})

    assert Minga.Buffer.content(buffer) == "a😀B\n"
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~ "Wrote"
  end

  test "client exit between capability lookup and request admission does not crash the Editor transition" do
    state = base_state()
    buffer = state.workspace.buffers.active
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{"documentFormattingProvider" => true}, :utf16)
           send(parent, {:exiting_client_ready, self()})
           receive do: (:exit_now -> :ok)
         end},
        id: {:exiting_client, make_ref()}
      )

    assert_receive {:exiting_client_ready, ^client}
    ref = Process.monitor(client)
    send(client, :exit_now)
    assert_receive {:DOWN, ^ref, :process, ^client, :normal}
    register_client(buffer, client)

    new_state = Formatting.format_buffer(state)

    assert LSPState.newest_format(new_state.lsp) == nil
  end

  test "a newer request for the same Buffer cancels and replaces the old request" do
    state = base_state()
    buffer = state.workspace.buffers.active
    client = fake_client(self())
    register_client(buffer, client)

    first_state = Formatting.format_buffer(state)
    assert_receive {:format_request, first_ref, _caller}

    second_state = Formatting.format_buffer(first_state)
    assert_receive {:cancel_request, ^first_ref}
    assert_receive {:format_request, second_ref, _caller}
    refute first_ref == second_ref
    refute LSPState.format_active?(second_state.lsp, first_ref)
    assert LSPState.format_active?(second_state.lsp, second_ref)

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 5}
        },
        "newText" => "LATE"
      }
    ]

    {after_late, effects} =
      LspEventHandler.handle(second_state, {:lsp_response, first_ref, {:ok, edits}})

    assert effects == [:render_now]
    assert Minga.Buffer.content(buffer) == "hello\n"
    assert LSPState.format_active?(after_late.lsp, second_ref)
  end

  for {reason, expected_not_saved_reason} <- [
        {:sync_unavailable, {:format_rejected, :sync_unavailable}},
        {:client_not_ready, {:format_rejected, :client_not_ready}},
        {:document_replaced, {:format_rejected, :document_replaced}},
        {:stale_document, :changed_during_format}
      ] do
    test "pre-send formatting admission refusal #{inspect(reason)} stops :w, :wq, save_then, and :quit_save instead of saving unformatted text" do
      reason = unquote(reason)
      expected_not_saved_reason = unquote(Macro.escape(expected_not_saved_reason))
      state = MingaEditor.Shell.Workflow.ensure_available(base_state("hello\n"))
      buffer = state.workspace.buffers.active
      path = BufferProcess.file_path(buffer)
      tab = MingaEditor.State.Tab.new_file(1, Path.basename(path))
      tab_bar = MingaEditor.State.TabBar.new(tab)

      shell_state =
        MingaEditor.Shell.Traditional.State.install_tab_bar(state.shell_runtime.state, tab_bar)

      state = %{
        state
        | shell_runtime:
            MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
      }

      client = fake_client(self())
      register_client(buffer, client)
      {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
      :ok = BufferProcess.insert_text(buffer, "unformatted ")

      # 1) :w stops without saving unformatted text.
      state_w = BufferManagement.execute(state, :save)
      assert_receive {:format_request, ref_w, _caller}

      {after_w, _effects} =
        LspEventHandler.handle(state_w, {:lsp_response, ref_w, {:error, reason}})

      assert File.read!(path) == "hello\n"
      assert BufferProcess.dirty?(buffer)
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(after_w) =~ "Save skipped"

      # 2) :wq stops without saving unformatted text or shutting down.
      state_wq = BufferManagement.execute(after_w, {:execute_ex_command, {:save_quit, []}})
      assert_receive {:format_request, ref_wq, _caller}

      {after_wq, _effects} =
        LspEventHandler.handle(state_wq, {:lsp_response, ref_wq, {:error, reason}})

      assert File.read!(path) == "hello\n"
      assert BufferProcess.dirty?(buffer)
      assert after_wq.workspace.buffers.active == buffer
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(after_wq) =~ "Save skipped"

      # 3) save_then stops and notifies its continuation with {:not_saved, _}.
      state_then =
        BufferManagement.save_then(after_wq, buffer, {__MODULE__, :record_save_outcome, [self()]})

      assert_receive {:format_request, ref_then, _caller}

      {_after_then, _effects} =
        LspEventHandler.handle(state_then, {:lsp_response, ref_then, {:error, reason}})

      assert_receive {:recorded_save_outcome, {:not_saved, not_saved_reason}}
      assert not_saved_reason == expected_not_saved_reason
      assert File.read!(path) == "hello\n"
      assert BufferProcess.dirty?(buffer)

      # 4) Native Save-and-Quit (:quit_save) clears :saving with :save_failed without saving unformatted text.
      port = start_lifecycle_port(self())
      quit_state = %{after_wq | frontend: %{after_wq.frontend | port_manager: port}}
      quit_state = BufferManagement.handle_application_quit_request(quit_state, 71)
      assert_receive {:lifecycle_attempt, <<0x1A, _::binary>>}
      quit_state = BufferManagement.handle_application_quit_decision(quit_state, 71, :save)
      assert quit_state.session.application_quit == {:saving, 71}
      assert_receive {:format_request, ref_quit, _caller}

      {after_quit, _effects} =
        LspEventHandler.handle(quit_state, {:lsp_response, ref_quit, {:error, reason}})

      assert File.read!(path) == "hello\n"
      assert BufferProcess.dirty?(buffer)
      assert after_quit.session.application_quit == :idle
      assert_receive {:lifecycle_attempt, <<0x1A, _::binary>>}
    end
  end

  test "sync Formatting.format_for_save/3 halts on :client_unavailable with exact notice and save_then outcome" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = BufferProcess.insert_text(buffer, "unformatted ")

    pending_state =
      BufferManagement.save_then(state, buffer, {__MODULE__, :kill_client_on_cancel, [client]})

    assert_receive {:format_request, _prior_ref, _caller}
    snapshot = Minga.Buffer.file_sync_revision(buffer)
    continuation = {:save_after_format, buffer, snapshot, :save}

    assert {:rejected, rejected_state} =
             Formatting.format_for_save(pending_state, buffer, continuation)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(rejected_state) ==
             "Save skipped: LSP format request rejected (client_unavailable)"

    assert File.read!(path) == "hello\n"
    assert BufferProcess.dirty?(buffer)

    client2 = fake_client(self())
    register_client(buffer, client2)

    pending_state2 =
      BufferManagement.save_then(
        rejected_state,
        buffer,
        {__MODULE__, :kill_client_on_cancel, [client2]}
      )

    assert_receive {:format_request, _prior_ref2, _caller}

    _after_then =
      BufferManagement.save_then(
        pending_state2,
        buffer,
        {__MODULE__, :record_save_outcome, [self()]}
      )

    assert_receive {:recorded_save_outcome, {:not_saved, {:format_rejected, :client_unavailable}}}
    assert File.read!(path) == "hello\n"
    assert BufferProcess.dirty?(buffer)
  end

  test "an admitted LSP formatter error still saves unformatted text on :w" do
    state = base_state("hello\n")
    buffer = state.workspace.buffers.active
    path = BufferProcess.file_path(buffer)
    client = fake_client(self())
    register_client(buffer, client)
    {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = BufferProcess.insert_text(buffer, "unformatted ")

    state_w = BufferManagement.execute(state, :save)
    assert_receive {:format_request, ref, _caller}
    state_w = admit_format(state_w, ref)

    {after_w, _effects} =
      LspEventHandler.handle(
        state_w,
        {:lsp_response, ref, {:error, %{"code" => -32_603, "message" => "formatter crashed"}}}
      )

    assert File.read!(path) == "unformatted hello\n"
    refute BufferProcess.dirty?(buffer)
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(after_w) =~ "Wrote"
  end

  @doc "Test callback recording the terminal save_then outcome."
  @spec record_save_outcome(EditorState.t(), term(), pid()) :: EditorState.t()
  def record_save_outcome(state, outcome, parent) do
    send(parent, {:recorded_save_outcome, outcome})
    state
  end

  @doc "Test callback killing an admitted LSP client during cancellation."
  @spec kill_client_on_cancel(EditorState.t(), term(), pid()) :: EditorState.t()
  def kill_client_on_cancel(state, _outcome, client) when is_pid(client) do
    mref = Process.monitor(client)
    Process.exit(client, :kill)

    receive do
      {:DOWN, ^mref, :process, ^client, _reason} -> :ok
    end

    state
  end

  defp start_lifecycle_port(parent) do
    start_supervised!(
      {Task, fn -> lifecycle_port_loop(parent) end},
      id: {:lifecycle_port, make_ref()}
    )
  end

  defp lifecycle_port_loop(parent) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:lifecycle_attempt, command})
        GenServer.reply(from, :accepted)
        lifecycle_port_loop(parent)
    end
  end

  defp register_client(buffer, client) do
    Minga.LSP.SyncServer.put_clients(buffer, [client])

    on_exit(fn ->
      try do
        Minga.LSP.SyncServer.remove_buffer(buffer)
      rescue
        ArgumentError -> :ok
      end
    end)
  end

  defp fake_client(parent, on_capabilities \\ fn -> :ok end) do
    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{"documentFormattingProvider" => true}, :utf16)
           send(parent, {:fake_format_client_ready, self()})
           fake_client_loop(parent, on_capabilities)
         end},
        id: {:fake_client, make_ref()}
      )

    assert_receive {:fake_format_client_ready, ^client}
    client
  end

  defp fake_client_loop(parent, on_capabilities) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        on_capabilities.()
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        fake_client_loop(parent, on_capabilities)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_client_loop(parent, on_capabilities)

      {:"$gen_cast",
       {:request_document_async, _uri, _buffer, _snapshot, "textDocument/formatting", _params,
        caller, ref}} ->
        send(parent, {:format_request, ref, caller})
        fake_client_loop(parent, on_capabilities)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, "textDocument/formatting", _params, caller, ref}} ->
        context = %Minga.LSP.DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: snapshot.sequence + 1,
          encoding: :utf16
        }

        send(parent, {:format_request, ref, caller})
        GenServer.reply(from, {:ok, ref, context})
        fake_client_loop(parent, on_capabilities)
    end
  end

  defp admit_format(state, ref) do
    {:ok, operation} = LSPState.fetch_format(state.lsp, ref)
    {path, version, sequence} = operation.identity

    context = %Minga.LSP.DocumentContext{
      client: operation.client,
      buffer: operation.buffer,
      uri: Minga.LSP.SyncServer.path_to_uri(path),
      buffer_file_path: path,
      buffer_revision: version,
      buffer_sequence: sequence,
      lsp_version: sequence + 1,
      encoding: operation.encoding
    }

    {state, []} = LspEventHandler.handle(state, {:lsp_document_admitted, ref, context})
    state
  end

  defp buffer_snapshot(buffer) do
    %{
      content: BufferProcess.content(buffer),
      cursor: BufferProcess.cursor(buffer),
      version: BufferProcess.version(buffer),
      dirty?: BufferProcess.dirty?(buffer),
      undo_source: BufferProcess.last_undo_source(buffer),
      redo_source: BufferProcess.last_redo_source(buffer)
    }
  end

  defp base_state(content \\ "hello\n") do
    path = Path.join(System.tmp_dir!(), "format-lsp-#{System.unique_integer([:positive])}.ex")
    File.write!(path, content)
    on_exit(fn -> File.rm(path) end)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, content: content},
        id: {:buffer, make_ref()}
      )

    workspace = %MingaEditor.Session.State{
      editing: VimState.new(),
      buffers: %Buffers{active: buffer, list: [buffer], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(1),
        map: %{1 => Window.new(1, buffer, 24, 80)},
        active: 1,
        next_id: 2
      }
    }

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: workspace
    }
  end
end
