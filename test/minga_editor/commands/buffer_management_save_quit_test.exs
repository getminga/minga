defmodule MingaEditor.Commands.BufferManagementSaveQuitTest do
  @moduledoc false

  # Uses the application shutdown callback, global --wait tracker, and a real external formatter.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Frontend.WaitRequestCompletion
  alias Minga.Frontend.WaitRequests
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias Minga.Session.ControllableSwapBackend
  alias Minga.Session.Swap
  alias Minga.Test.Call
  alias MingaAgent.ProjectView
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.ModalOverlay.Conflict
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar

  @moduletag :tmp_dir
  @external_format_fixture Path.expand("../../fixtures/formatter_stream_fixture.sh", __DIR__)

  setup_all do
    case Process.whereis(WaitRequests) do
      nil ->
        {:ok, tracker} = WaitRequests.start_link()
        on_exit(fn -> GenServer.stop(tracker, :normal) end)

      _pid ->
        :ok
    end

    :ok
  end

  setup %{tmp_dir: root} do
    previous_shutdown_fn = Application.get_env(:minga, :shutdown_fn)
    test_pid = self()

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :shutdown_fn, fn status -> send(test_pid, {:shutdown, status}) end)

    on_exit(fn ->
      case previous_shutdown_fn do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        nil -> Application.delete_env(:minga, :shutdown_fn)
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        shutdown_fn -> Application.put_env(:minga, :shutdown_fn, shutdown_fn)
      end

      cleanup_tmp_buffers(root)
    end)

    :ok
  end

  @spec cleanup_tmp_buffers(String.t()) :: :ok
  defp cleanup_tmp_buffers(root) do
    prefix = Path.expand(root) <> "/"

    Minga.Buffer.Registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.each(fn {path, pid} ->
      if is_binary(path) and String.starts_with?(path, prefix) do
        DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, pid)
      end
    end)
  end

  for {ex, action} <- [{"wq", :save_quit}, {"q!", :force_quit}] do
    test "resolved :#{ex} waits for the held Reject before closing only its split", %{
      tmp_dir: root
    } do
      {ctx, buffer, path, other, other_path} = review_quit_buffers(root, :split)
      assert active_buffer(ctx) == buffer
      pane = active_window_id(ctx)
      controller = hold_review_write(ctx, buffer, path)

      try do
        state = admit_resolved_ex(ctx, unquote(action))
        assert {:split, _, _, _, _} = state.workspace.windows.tree
        assert state.workspace.windows.active == pane
        assert File.read!(path) == "after"
        assert Buffer.dirty?(other)
      after
        send(controller, :continue_review_write)
      end

      wait_until(ctx, &match?({:leaf, _}, &1.workspace.windows.tree))
      assert File.read!(path) == "before"
      assert File.read!(other_path) == "other"
      assert Buffer.content(other) == "pending other"
      assert Buffer.dirty?(other)
      refute_received {:shutdown, 0}
    end
  end

  for hold <- [:lookup, :startup, :dial] do
    test "opening, editing, saving and quitting do not await #{hold}", %{tmp_dir: dir} do
      caller = self()

      gate = fn stage ->
        if stage == unquote(hold) do
          send(caller, {:held, stage, self()})

          held_until(:resume)
        end
      end

      manager =
        start_supervised!(
          {Minga.Distribution.ConnectionManager,
           name: nil,
           timeout: 30_000,
           load_fun: fn ->
             gate.(:lookup)

             {:ok,
              [
                %{
                  name: "build",
                  node: :"build@remote.example",
                  cookie: :abcdefghijklmnopqrstuvwxyz123456
                }
              ]}
           end,
           start_fun: fn ->
             gate.(:startup)
             :ok
           end,
           set_cookie_fun: fn _, _ -> true end,
           connect_fun: fn _ ->
             gate.(:dial)
             false
           end}
        )

      path = Path.join(dir, "local.txt")
      File.write!(path, "before\n")

      editor =
        start_editor("",
          project_root: dir,
          connection_manager: manager,
          rendering: :disabled
        )

      refute_received {:held, _, _}
      send_keys_sync(editor, " ah")

      if unquote(hold) != :lookup do
        wait_until(
          editor,
          &match?(
            %{lookup: nil},
            MingaEditor.Shell.Traditional.HostsDrawerWorkflow.shown(&1)
          ),
          message: "expected the host list"
        )

        send_keys_sync(editor, "c")
      end

      assert_receive {:held, unquote(hold), waiter}

      try do
        send_keys_sync(editor, "q:e #{path}<CR>")

        wait_until(editor, fn _ -> Buffer.file_path(active_buffer(editor)) == path end,
          message: "expected the local file to open while remote work was held"
        )

        send_keys_sync(editor, "iSaved <Esc>:w<CR>")

        wait_until(editor, fn _ -> File.read(path) == {:ok, "Saved before\n"} end,
          message: "expected a local disk save while remote work was held"
        )

        send_keys_sync(editor, "<Space>qq")
        assert_receive {:shutdown, 0}
        check_held(waiter)
      after
        send(waiter, :resume)
      end
    end
  end

  for command <- ["wq", "wqa"] do
    test "#{command}: a cancelled quit ignores a late remote acknowledgement and preserves newer edits",
         %{tmp_dir: root} do
      {ctx, buffer, path} = held_remote_buffer(root, :stop)
      send_keys_sync(ctx, "iSent <Esc>")
      send_ex_sync(ctx, unquote(command))
      assert_receive {:held_file, worker, ^buffer}
      assert File.read!(path) == "Sent before\n"
      assert %QuitPrompt{saving: ref} = pending_quit(ctx)
      assert is_reference(ref)
      assert Buffer.dirty?(buffer)
      send_keys_sync(ctx, "<Esc>0iNew <Esc>")
      assert pending_quit(ctx) == nil
      expected = Buffer.content(buffer)
      assert expected == "New Sent before\n"
      local_disk_save(ctx, root)
      release_file(worker)
      await_settled(ctx, buffer)
      assert Buffer.content(buffer) == expected
      assert Buffer.dirty?(buffer)
      assert File.read!(path) == "Sent before\n"
      refute_received {:shutdown, _}
      assert Buffer.save(buffer) == :ok
      assert File.read!(path) == expected
      refute Buffer.dirty?(buffer)
    end
  end

  for command <- ["wa", "wqa"] do
    test "#{command}: local bytes reach disk first, and a lost remote acknowledgement never cleans or retries",
         %{tmp_dir: root} do
      {ctx, buffer, path} = held_remote_buffer(root, :stop)
      :ok = Buffer.insert_text(buffer, "Sent ")
      local = Path.join(root, "here.txt")
      File.write!(local, "here")
      :ok = MingaEditor.open_file(ctx.editor, local)
      send_keys_sync(ctx, "iLocal <Esc>")
      send_ex_sync(ctx, unquote(command))
      assert_receive {:held_file, worker, ^buffer}
      assert File.read!(local) == "Local here"
      assert File.read!(path) == "Sent before\n"
      assert Buffer.dirty?(buffer)
      assert :ok = Buffer.insert_text(buffer, "new")
      Process.exit(worker, :kill)
      await_settled(ctx, buffer)
      assert Buffer.dirty?(buffer)
      assert BufferProcess.save_conflict_blocked?(buffer)
      assert {:error, :file_changed} = Buffer.save(buffer)
      assert File.read!(path) == "Sent before\n"
      refute_received {:shutdown, _}
    end
  end

  test "discard completes while the remote write waits, cancel leaves both buffers editable", %{
    tmp_dir: root
  } do
    {ctx, buffer, path} = held_remote_buffer(root, :start)
    send_keys_sync(ctx, "iRemote <Esc>:w<CR>")
    assert_receive {:held_file, worker, ^buffer}
    assert File.read!(path) == "before\n"
    assert Buffer.content(buffer) == "Remote before\n"
    send_keys_sync(ctx, "<Space>qq")
    assert %QuitPrompt{unsaved: 1} = pending_quit(ctx)
    send_keys_sync(ctx, "<Esc>")
    local_disk_save(ctx, root)
    send_keys_sync(ctx, "<Space>qqd")
    assert_receive {:shutdown, 0}
    check_held(worker)
    assert File.read!(path) == "before\n"
    Process.exit(worker, :kill)
  end

  test "a late remote save conflict cannot open over the local file I switched to", %{
    tmp_dir: root
  } do
    {ctx, buffer, path} = held_remote_buffer(root, :start)
    send_keys_sync(ctx, "iDraft <Esc>:w<CR>")
    assert_receive {:held_file, worker, ^buffer}
    File.write!(path, "new remote bytes")
    local_disk_save(ctx, root)
    local = active_buffer(ctx)
    release_file(worker)
    settled = await_settled(ctx, buffer)
    assert settled.workspace.buffers.active == local
    assert settled.shell_runtime.state.modal == :none

    assert %{title: "File changed on server." <> _} =
             MingaEditor.UI.NotificationCenter.newest_error(settled.feedback.notifications)

    assert Buffer.content(buffer) == "Draft before\n"
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "new remote bytes"
  end

  test "a failed remote Save As open leaves the clean original writable", %{tmp_dir: root} do
    path = Path.join(root, "original.txt")
    File.write!(path, "original")
    buffer = start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})
    assert {:error, :enoent} = BufferProcess.save_as(buffer, Path.join(root, "missing/copy.txt"))
    assert Buffer.file_path(buffer) == path
    refute Buffer.dirty?(buffer)
    refute BufferProcess.save_conflict_blocked?(buffer)
    :ok = Buffer.insert_text(buffer, "still ")
    assert :ok = Buffer.save(buffer)
    assert File.read!(path) == "still original"
  end

  test "a debounce expiring behind a remote reload still saves the newer edit", %{tmp_dir: root} do
    {ctx, buffer, path} = held_remote_buffer(root, :stop)
    assert {:ok, 60_000} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 60_000)
    reader = Task.async(fn -> Buffer.reload(buffer) end)
    assert_receive {:held_file, worker, ^buffer}
    :ok = Buffer.insert_text(buffer, "new ")
    expired = Call.state(buffer).auto_save_token
    assert is_reference(expired)
    send(buffer, {:auto_save, expired})
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "before\n"
    release_file(worker)
    assert {:error, :stale} = Task.await(reader, wait_timeout())
    resumed = Call.state(buffer).auto_save_token
    assert is_reference(resumed) and resumed != expired
    send(buffer, {:auto_save, resumed})

    wait_until(ctx, fn _ -> not Buffer.dirty?(buffer) end,
      observe: [buffer],
      message: "expected deferred autosave"
    )

    assert File.read!(path) == "new before\n"
    assert Buffer.content(buffer) == "new before\n"
  end

  test "a remote reload waiting for metadata neither blocks local save and clean quit nor applies over an edit",
       %{tmp_dir: root} do
    {ctx, buffer, path} = held_remote_buffer(root, :stop)
    File.write!(path, "outside")
    reader = Task.async(fn -> Buffer.reload(buffer) end)
    assert_receive {:held_file, worker, ^buffer}
    assert Buffer.file_path(buffer) == path
    assert Buffer.content(buffer) == "before\n"
    local_disk_save(ctx, root)
    send_keys_sync(ctx, "<Space>qq")
    assert_receive {:shutdown, 0}
    # The test shutdown callback leaves the editor alive. An edit before the reply must still win.
    assert :ok = Buffer.insert_text(buffer, "new ")
    release_file(worker)
    assert {:error, :stale} = Task.await(reader, wait_timeout())
    assert Buffer.content(buffer) == "new before\n"
    assert Buffer.dirty?(buffer)
  end

  for operation <- [:force_save, :save_as] do
    test "#{operation} keeps the original revision dirty while metadata and local writes progress",
         %{tmp_dir: root} do
      {ctx, buffer, original} = held_remote_buffer(root, :stop)
      target = if unquote(operation) == :save_as, do: Path.join(root, "copy.txt"), else: original
      :ok = Buffer.insert_text(buffer, "Sent ")

      writer =
        Task.async(fn ->
          if unquote(operation) == :save_as,
            do: BufferProcess.save_as(buffer, target),
            else: BufferProcess.force_save(buffer)
        end)

      assert_receive {:held_file, worker, ^buffer}
      assert Buffer.file_path(buffer) == original
      assert Buffer.dirty?(buffer)
      assert File.read!(target) == "Sent before\n"
      assert :ok = Buffer.insert_text(buffer, "newer ")
      local_disk_save(ctx, root)
      send_keys_sync(ctx, "<Space>qq")
      assert %QuitPrompt{unsaved: 1} = pending_quit(ctx)
      send_keys_sync(ctx, "<Esc>")
      release_file(worker)
      assert :ok = Task.await(writer, wait_timeout())
      assert Buffer.file_path(buffer) == target
      assert Buffer.dirty?(buffer)
      assert Buffer.content(buffer) =~ "newer"
      assert File.read!(target) == "Sent before\n"
      refute_received {:shutdown, _}
    end
  end

  test "an interrupted worker cannot clear dirty state or close the editor after an explicit quit save",
       %{tmp_dir: root} do
    {ctx, buffer, path} = held_remote_buffer(root, :start)
    send_keys_sync(ctx, "iRemote <Esc><Space>qqs")
    assert_receive {:held_file, worker, ^buffer}
    assert %QuitPrompt{saving: ref} = pending_quit(ctx)
    assert is_reference(ref)
    send(Minga.Distribution.Work, {:timeout, worker})
    await_settled(ctx, buffer)
    assert Buffer.dirty?(buffer)
    assert BufferProcess.save_conflict_blocked?(buffer)
    assert File.read!(path) == "before\n"
    refute_received {:shutdown, _}
  end

  defp held_remote_buffer(root, stage) do
    path = Path.join(root, "there.txt")
    File.write!(path, "before\n")
    buffer = start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})
    ctx = start_editor_with_buffer(buffer, project_root: root)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:minga, :remote, :file, stage],
        &__MODULE__.hold_file/4,
        {self(), buffer, ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    {ctx, buffer, path}
  end

  @spec hold_file([atom()], map(), map(), {pid(), pid(), reference()}) :: :ok
  def hold_file(_, _, %{buffer: buffer}, {test, buffer, id}) do
    :ok = :telemetry.detach(id)
    send(test, {:held_file, self(), buffer})

    held_until(:release_file)
  end

  def hold_file(_, _, _, _), do: :ok

  defp held_until(release) do
    receive do
      ^release ->
        :ok

      {:check, caller, ref} ->
        send(caller, {:held, ref})
        held_until(release)
    end
  end

  defp check_held(worker) do
    ref = make_ref()
    send(worker, {:check, self(), ref})
    assert_receive {:held, ^ref}
  end

  defp release_file(worker) do
    check_held(worker)
    send(worker, :release_file)
  end

  defp await_settled(ctx, buffer) do
    wait_until(
      ctx,
      fn state ->
        Call.state(buffer).remote_io == nil and state.remote.requests == %{} and
          state.session.pending_quit == nil
      end,
      observe: [buffer],
      message: "expected the file result in both owners"
    )
  end

  defp local_disk_save(ctx, root) do
    path = Path.join(root, "local.txt")
    File.write!(path, "local\n")
    send_ex_sync(ctx, "e #{path}")
    assert Buffer.file_path(active_buffer(ctx)) == path
    send_keys_sync(ctx, "iSaved <Esc>:w<CR>")
    assert File.read!(path) == "Saved local\n"
    refute Buffer.dirty?(active_buffer(ctx))
  end

  test "resolved :wqa waits for the held Reject then saves every dirty file before quitting",
       %{tmp_dir: root} do
    {ctx, buffer, path, other, other_path} = review_quit_buffers(root, :single)
    controller = hold_review_write(ctx, buffer, path)

    try do
      state = admit_resolved_ex(ctx, :save_quit_all)
      assert state.workspace.buffers.active == other
      assert File.read!(path) == "after"
      assert File.read!(other_path) == "other"
      assert Buffer.dirty?(other)
      refute_received {:shutdown, 0}
    after
      send(controller, :continue_review_write)
    end

    assert_receive {:shutdown, 0}
    assert File.read!(path) == "before"
    assert File.read!(other_path) == "pending other"
    refute Buffer.dirty?(other)
  end

  defp review_quit_buffers(root, windows) do
    dir = Path.join(root, "held-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    path = Path.join(dir, "review.txt")
    File.write!(path, "before")

    buffer =
      start_supervised!(
        {Buffer, file_path: path, persistence_file_system: Minga.Buffer.ControllableFileSystem}
      )

    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)

    revision =
      Minga.Buffer.FileMutation.revision("before", Buffer.version(buffer), {:buffer, path})

    assert {:ok, _} =
             Buffer.conditional_mutate(
               buffer,
               revision,
               {:replace, "after"},
               {:buffer, path},
               {:minga, "held-quit", "edit"}
             )

    ctx = start_editor_with_buffer(buffer)
    original_window = active_window_id(ctx)

    if windows == :split do
      send_ex_sync(ctx, "vsplit")

      Call.replace_state(ctx.editor, fn state ->
        other_window = Enum.find(Map.keys(state.workspace.windows.map), &(&1 != original_window))
        MingaEditor.WindowFocus.focus(state, other_window)
      end)
    end

    other_path = Path.join(dir, "other.txt")
    File.write!(other_path, "other")
    :ok = MingaEditor.open_file(ctx.editor, other_path)
    other = active_buffer(ctx)
    assert {:ok, 0} = Buffer.set_option(other, :auto_save_delay_ms, 0)
    assert :ok = Buffer.insert_text(other, "pending ")

    if windows == :split do
      Call.replace_state(ctx.editor, &MingaEditor.WindowFocus.focus(&1, original_window))
    end

    {ctx, buffer, path, other, other_path}
  end

  defp hold_review_write(ctx, buffer, path) do
    owner = self()

    controller =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:local_save_before_commit, ^buffer, _, ^path} = held ->
               send(owner, held)

               receive do
                 :continue_review_write -> send(buffer, :continue_local_save_commit)
               end

               release_later_commits(buffer)
           end
         end}
      )

    assert {:ok, offer, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, "held-quit"}})

    Call.replace_state(
      buffer,
      &put_in(&1.local_persistence.file_system_options, controller: controller)
    )

    Call.replace_state(ctx.editor, fn state ->
      MingaEditor.Shell.Traditional.InFileReview.reject_blocker(state, buffer, offer, path)
    end)

    assert_receive {:local_save_before_commit, ^buffer, _, ^path}
    controller
  end

  defp release_later_commits(buffer) do
    receive do
      {:local_save_before_commit, ^buffer, _, _} -> send(buffer, :continue_local_save_commit)
    end

    release_later_commits(buffer)
  end

  # The raw keys would be held before Ex resolves them, bypassing the command owner's admission.
  defp admit_resolved_ex(ctx, action) do
    :sys.replace_state(
      ctx.editor,
      fn state ->
        MingaEditor.Commands.execute(state, {:execute_ex_command, {action, []}})
      end,
      1_000
    )
  end

  for {format_reply, focus} <- [
        {{:ok, []}, :same},
        {{:error, :formatter_failed}, :same},
        {{:ok, []}, :other},
        {:timeout, :same}
      ] do
    test "confirmed Save As holds later edits through #{inspect(format_reply)} with #{focus} focus",
         %{
           tmp_dir: root
         } do
      path = Path.join(root, "source.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      buffer = ctx.buffer
      assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
      assert {:ok, _} = Buffer.set_option(buffer, :format_on_save, true)

      if unquote(focus) == :other do
        other = Path.join(root, "other.txt")
        File.write!(other, "other")
        :ok = MingaEditor.open_file(ctx.editor, other)
        run_command(ctx, "buffer_prev")
        assert active_buffer(ctx) == buffer
      end

      client = fake_lsp_client(self())
      Minga.LSP.SyncServer.put_clients(buffer, [client])
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

      Call.replace_state(ctx.editor, fn state ->
        caps = %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui, semantic_ui: true}
        put_in(state.frontend.capabilities, caps)
      end)

      assert %{frontend: %{file_dialog: {:save_as, id, ^buffer}}} =
               run_command(ctx, "save_as_dialog")

      destination = Path.join(root, "copy.txt")

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:file_dialog_result, id, {:save_as, destination}}}}
      )

      assert_receive {:format_request, ref, _caller}

      send(ctx.editor, {:minga_input, {:paste_event, "later "}})
      Call.state(ctx.editor)
      assert Buffer.content(buffer) == "original"
      refute File.exists?(destination)

      if unquote(focus) == :other do
        run_command(ctx, "buffer_next")
        refute active_buffer(ctx) == buffer
      end

      admit_format(ctx, buffer, client, ref)

      case unquote(Macro.escape(format_reply)) do
        :timeout -> send(ctx.editor, {:lsp_format_timeout, ref})
        reply -> send(ctx.editor, {:lsp_response, ref, reply})
      end

      Call.state(ctx.editor)

      assert File.read!(destination) == "original"

      if unquote(focus) == :other do
        assert Buffer.content(buffer) == "original"
        assert Buffer.content(active_buffer(ctx)) == "other"
        run_command(ctx, "buffer_prev")
      end

      assert Buffer.content(buffer) =~ "later "
      assert Buffer.dirty?(buffer)
    end
  end

  test "Escape cancels a confirmed Save As formatter without turning older Insert typing into Vim commands",
       %{tmp_dir: root} do
    ctx = start_save_as_source(root)
    send_keys_sync(ctx, "i")
    {_client, ref, destination} = hold_save_as_format(ctx, root)
    buffer = ctx.buffer

    send_keys_sync(ctx, "x")
    assert Buffer.content(buffer) == "original"

    send_keys_sync(ctx, "<Esc>")

    assert_receive {:cancel_request, ^ref}
    assert Buffer.content(buffer) == "xoriginal"
    assert editor_mode(ctx) == :insert
    refute File.exists?(destination)

    # Later Escape is Vim input again, not another formatter cancellation.
    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :normal
  end

  for another_save? <- [false, true] do
    test "Save As replays the active pane's prefix ahead of its parked sibling (another save: #{another_save?})",
         %{tmp_dir: root} do
      ctx = start_save_as_source(root)
      {first, second} = split_save_source(ctx)
      {client, ref, destination} = hold_save_as_format(ctx, root)
      next_destination = Path.join(root, "next.txt")

      if unquote(another_save?), do: confirm_save_destination(ctx, next_destination)
      send_save_paste(ctx, "first ")
      assert run_command(ctx, "window_right").workspace.windows.active == second
      send_save_paste(ctx, "second ")
      assert run_command(ctx, "window_left").workspace.windows.active == first

      complete_save_as_format(ctx, client, ref)

      assert File.read!(destination) == "original"

      if unquote(another_save?) do
        assert_receive {:format_request, next_ref, _caller}
        assert Buffer.content(ctx.buffer) == "original"
        complete_save_as_format(ctx, client, next_ref)
        assert File.read!(next_destination) == "original"
      end

      assert Buffer.content(ctx.buffer) == "first original"
      assert run_command(ctx, "window_right").workspace.windows.active == second
      assert Buffer.content(ctx.buffer) == "second first original"
    end
  end

  for close <- [:before_settlement, :after_settlement] do
    test "closing a pane #{close} retires only its physical input and preserves Save As and native Quit",
         %{tmp_dir: root} do
      ctx = start_save_as_source(root)
      {first, second} = split_save_source(ctx)
      {client, ref, destination} = hold_save_as_format(ctx, root)
      buffer = ctx.buffer
      next_destination = Path.join(root, "next.txt")
      send_save_paste(ctx, "from the closed pane ")

      confirm_save_destination(ctx, next_destination)

      assert {:ok, _} = Buffer.set_option(buffer, :format_on_save, false)

      if unquote(close) == :after_settlement do
        refute MingaEditor.FocusOwner.document_keyboard?(run_command(ctx, "view_messages"))
        complete_save_as_format(ctx, client, ref)
        assert File.read!(destination) == "original"
      end

      refute File.exists?(next_destination)
      closed = run_command(ctx, "window_close")
      refute Map.has_key?(closed.workspace.windows.map, first)
      assert closed.workspace.windows.active == second
      assert closed.workspace.buffers.active == buffer

      port = lifecycle_port(self(), [:accepted])
      Call.replace_state(ctx.editor, &install_lifecycle_port(&1, port))
      send(ctx.editor, {:minga_input, {:application_quit_request, 526}})

      if unquote(close) == :before_settlement do
        assert Call.state(ctx.editor).session.application_quit == {:requesting, 526}
        complete_save_as_format(ctx, client, ref)
      end

      assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 526::32, 1, _::binary>>}
      assert File.read!(destination) == "original"
      assert File.read!(next_destination) == "original"
      assert Buffer.content(buffer) == "original"
    end
  end

  test "closing the tracked pane replays the surviving pane's edit before a confirmed Save As",
       %{tmp_dir: root} do
    clipboard = Minga.Test.ClipboardFixture.start!()
    Mox.stub(Minga.Clipboard.Mock, :read, fn -> "from the closed pane " end)
    ctx = start_save_as_source(root, clipboard_server: clipboard)
    {first, second} = split_save_source(ctx)
    {client, ref, destination} = hold_save_as_format(ctx, root)
    next_destination = Path.join(root, "next.txt")

    run_command(ctx, "paste_system_clipboard")
    wait_until(ctx, &is_nil(&1.interaction.clipboard_paste))
    assert run_command(ctx, "window_right").workspace.windows.active == second
    send_save_paste(ctx, "from the surviving pane ")
    assert run_command(ctx, "window_left").workspace.windows.active == first
    confirm_save_destination(ctx, next_destination)
    assert {:ok, _} = Buffer.set_option(ctx.buffer, :format_on_save, false)

    refute MingaEditor.FocusOwner.document_keyboard?(run_command(ctx, "view_messages"))
    complete_save_as_format(ctx, client, ref)
    assert File.read!(destination) == "original"
    refute File.exists?(next_destination)

    closed = run_command(ctx, "window_close")
    refute Map.has_key?(closed.workspace.windows.map, first)
    assert closed.workspace.windows.active == second
    assert File.read!(next_destination) == "from the surviving pane original"
    assert Buffer.content(ctx.buffer) == "from the surviving pane original"
  end

  defp start_save_as_source(root, opts \\ []) do
    path = Path.join(root, "source.txt")
    File.write!(path, "original")
    ctx = start_editor("original", [file_path: path] ++ opts)
    assert {:ok, 0} = Buffer.set_option(ctx.buffer, :auto_save_delay_ms, 0)
    assert {:ok, _} = Buffer.set_option(ctx.buffer, :format_on_save, true)
    ctx
  end

  defp hold_save_as_format(ctx, root) do
    buffer = ctx.buffer
    client = fake_lsp_client(self())
    SyncServer.put_clients(buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)

    Call.replace_state(ctx.editor, fn state ->
      caps = %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui, semantic_ui: true}
      put_in(state.frontend.capabilities, caps)
    end)

    destination = Path.join(root, "copy.txt")
    confirm_save_destination(ctx, destination)
    assert_receive {:format_request, ref, _caller}
    {client, ref, destination}
  end

  defp confirm_save_destination(ctx, destination) do
    buffer = ctx.buffer

    assert %{frontend: %{file_dialog: {:save_as, id, ^buffer}}} =
             run_command(ctx, "save_as_dialog")

    send(
      ctx.editor,
      {:minga_input, {:gui_action, {:file_dialog_result, id, {:save_as, destination}}}}
    )
  end

  defp split_save_source(ctx) do
    send_ex_sync(ctx, "vsplit")
    first = active_window_id(ctx)

    [{second, %{content: {:buffer, _}}}] =
      Enum.reject(editor_state(ctx).workspace.windows.map, fn {id, _} -> id == first end)

    {first, second}
  end

  defp send_save_paste(ctx, text) do
    send(ctx.editor, {:minga_input, {:paste_event, text}})
    Call.state(ctx.editor)
  end

  defp complete_save_as_format(ctx, client, ref) do
    admit_format(ctx, ctx.buffer, client, ref)
    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    Call.state(ctx.editor)
  end

  test "failed :wq keeps the window open and preserves the save notice" do
    ctx = start_editor("")
    send_ex_sync(ctx, "new")
    active_before = active_buffer(ctx)
    windows_before = editor_state(ctx).workspace.windows.tree

    send_ex_sync(ctx, "wq")

    assert active_buffer(ctx) == active_before
    assert editor_state(ctx).workspace.windows.tree == windows_before
    assert notice_message(ctx) == "No file name — use :w <filename>"
    refute_received {:shutdown, 0}
  end

  test ":qa from a conversation waits for a running file tree operation" do
    ctx = start_editor("")
    open_conversation(ctx, "task-a")
    chat = active_window_id(ctx)

    effect = %Minga.Test.EffectProbe{
      test_pid: self(),
      label: :file_tree_busy,
      payloads: [],
      action: :wait
    }

    assert {:ok, _, :running} = MingaEditor.FileTree.Mutation.schedule(editor_state(ctx), effect)
    assert_receive {:effect_started, :file_tree_busy, worker, []}

    quit = fn state -> BufferManagement.execute(state, :quit_all) end

    Call.replace_state(ctx.editor, quit)
    assert notice_message(ctx) =~ "File tree operation in progress"
    assert active_window_id(ctx) == chat
    refute_received {:shutdown, 0}

    send(worker, {:release_effect, :file_tree_busy})
    assert_receive {:effect_applied, :file_tree_busy, {:completed, []}}
    Call.replace_state(ctx.editor, quit)
    assert_receive {:shutdown, 0}
  end

  test "force quit reports a failed review swap discard and leaves the generation recoverable",
       %{tmp_dir: root} do
    path = Path.join(root, "discard-failed.txt")
    swap_dir = Path.join(root, "swap")
    File.write!(path, "saved text")
    ctx = start_editor("", swap_dir: swap_dir)

    buffer =
      start_supervised!(
        {BufferProcess,
         file_path: path,
         swap_dir: swap_dir,
         swap_backend: ControllableSwapBackend,
         swap_backend_options: [controller: self()]},
        id: make_ref()
      )

    assert :ok = Buffer.replace_content(buffer, "reviewed later", :agent)
    save = Task.async(fn -> Buffer.save(buffer) end)
    # The save writes its pending review checkpoint before the file, then promotes it.
    assert_receive {:swap_prepare, ^buffer, generation, ^path, "reviewed later"}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert :ok = Task.await(save, wait_timeout())

    assert :ok = Buffer.replace_content(buffer, "discarded text", :agent)
    send(buffer, :write_swap)
    assert_receive {:swap_prepare, worker, generation, ^path, "discarded text"}
    send(worker, {:swap_prepare_result, generation, :ok})
    assert_receive {:swap_published, ^buffer, ^worker, ^generation, ^path, "discarded text", :ok}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        quit = Task.async(fn -> send_ex_sync(ctx, "qa!") end)
        assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
        send(buffer, {:swap_prepare_result, generation, {:error, :disk_full}})
        Task.await(quit, wait_timeout())
      end)

    assert_receive {:shutdown, 1}
    refute_received {:shutdown, 0}
    assert log =~ "Quit did not discard the swap for #{path}: :disk_full"

    assert {:ok, %{kind: :dirty}, "discarded text"} =
             Swap.read(Swap.swap_path(path, swap_dir: swap_dir))

    cleanup = Task.async(fn -> BufferProcess.release_swap(buffer, swap_dir) end)
    assert_receive {:swap_prepare, ^buffer, generation, ^path, ""}
    send(buffer, {:swap_prepare_result, generation, :ok})
    assert :ok = Task.await(cleanup, wait_timeout())
  end

  test ":wq in a split saves and closes that window, keeping the other", %{tmp_dir: root} do
    first_path = Path.join(root, "first.txt")
    second_path = Path.join(root, "second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    send_ex_sync(ctx, "vsplit")
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    :ok = Buffer.insert_text(active_buffer(ctx), " edited")

    send_ex_sync(ctx, "wq")

    assert File.read!(second_path) == " editedsecond"
    assert {:leaf, _only} = editor_state(ctx).workspace.windows.tree
    assert active_buffer(ctx) == first_buffer
    refute_received {:shutdown, 0}
  end

  test "LSP format timeout lets :wq save and close only through the continuation", %{
    tmp_dir: root
  } do
    path = Path.join(root, "lsp-timeout-wq.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(path) == "file"
    refute_received {:shutdown, 0}

    admit_format(ctx, buffer, client, ref)
    send(ctx.editor, {:lsp_format_timeout, ref})
    Call.state(ctx.editor)

    assert_receive {:shutdown, 0}
    assert File.read!(path) == " editedfile"
  end

  test "a stalled formatter that has not admitted :wq cannot save or close after the format timer",
       %{tmp_dir: root} do
    path = Path.join(root, "lsp-unadmitted-timeout.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    client = fake_lsp_client(self())
    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    {:ok, _} = BufferProcess.set_option(ctx.buffer, :format_on_save, true)
    :ok = Buffer.insert_text(ctx.buffer, " edited")
    send_ex_sync(ctx, "wq")
    assert_receive {:format_request, ref, _worker}

    send(ctx.editor, {:lsp_format_timeout, ref})
    assert_receive {:cancel_request, ^ref}
    assert active_buffer(ctx) == ctx.buffer
    assert File.read!(path) == "file"
    assert Buffer.dirty?(ctx.buffer)
    refute_received {:shutdown, 0}
  end

  test "a client exit after admitting :wq keeps the admitted formatter-failure policy",
       %{tmp_dir: root} do
    path = Path.join(root, "lsp-admitted-client-exit.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    client = fake_lsp_client(self())
    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)

    {:ok, _} = BufferProcess.set_option(ctx.buffer, :format_on_save, true)
    :ok = Buffer.insert_text(ctx.buffer, " edited")
    send_ex_sync(ctx, "wq")
    assert_receive {:format_request, ref, worker}
    send(client, {:admit_format_and_exit, worker, ref, format_context(ctx.buffer, client)})

    assert_receive {:shutdown, 0}
    assert File.read!(path) == " editedfile"
  end

  test "the quit prompt's s formats on save like :w and the native Quit before it saves and quits",
       %{
         tmp_dir: root
       } do
    path = Path.join(root, "quit-prompt-format.txt")
    File.write!(path, "file")
    ctx = start_editor("file", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    send_keys_sync(ctx, "<Space>qq")
    assert %QuitPrompt{origin: :editor, unsaved: 1} = pending_quit(ctx)
    send_keys_sync(ctx, "s")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(path) == "file"
    refute_received {:shutdown, 0}

    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    Call.state(ctx.editor)

    assert_receive {:shutdown, 0}
    assert File.read!(path) == " editedfile"
  end

  test "async :wq in a split closes the window it was typed in once its format finishes", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    File.write!(first_path, "first")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    send_ex_sync(ctx, "vsplit")

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    assert File.read!(first_path) == "first"
    assert {:split, _, _, _, _} = editor_state(ctx).workspace.windows.tree

    admit_format(ctx, first_buffer, client, ref)
    send(ctx.editor, {:lsp_format_timeout, ref})
    Call.state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    assert {:leaf, _only} = editor_state(ctx).workspace.windows.tree
    refute_received {:shutdown, 0}
  end

  test "async :wq whose format finishes after you moved to the other window only saves", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    c_path = Path.join(root, "c.txt")
    File.write!(first_path, "first")
    File.write!(c_path, "c")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    send_ex_sync(ctx, "vsplit")
    :ok = MingaEditor.open_file(ctx.editor, c_path)
    c_buffer = active_buffer(ctx)
    run_command(ctx, "window_right")
    assert active_buffer(ctx) == first_buffer

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    run_command(ctx, "window_left")
    assert active_buffer(ctx) == c_buffer

    admit_format(ctx, first_buffer, client, ref)
    send(ctx.editor, {:lsp_format_timeout, ref})
    Call.state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    assert {:split, _, _, _, _} = editor_state(ctx).workspace.windows.tree
    assert active_buffer(ctx) == c_buffer
    refute_received {:shutdown, 0}
  end

  test "async :wq whose format finishes while a conversation is in front only saves", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    File.write!(first_path, "first")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(first_buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(first_buffer) end)

    assert {:ok, _previous} = BufferProcess.set_option(first_buffer, :format_on_save, true)
    :ok = Buffer.insert_text(first_buffer, " edited")
    source = active_window_id(ctx)

    send_ex_sync(ctx, "wq")

    assert_receive {:format_request, ref, _caller}
    open_conversation(ctx, "task-b")
    chat = active_window_id(ctx)
    admit_format(ctx, first_buffer, client, ref)
    send(ctx.editor, {:lsp_format_timeout, ref})
    Call.state(ctx.editor)

    assert File.read!(first_path) == " editedfirst"
    state = editor_state(ctx)
    assert state.workspace.windows.active == chat
    assert Conversations.focused_id(state) == "task-b"

    assert {:ok, %{content: {:buffer, ^first_buffer}}} =
             Windows.fetch(state.workspace.windows, source)

    refute_received {:shutdown, 0}
  end

  test "failed :wqa does not shut down and stops before later buffers", %{tmp_dir: root} do
    later_path = Path.join(root, "later.txt")
    File.write!(later_path, "later")

    ctx = start_editor("")
    first_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, "first")
    :ok = MingaEditor.open_file(ctx.editor, later_path)
    later_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(later_buffer, " changed")

    send_ex_sync(ctx, "wqa")

    refute_received {:shutdown, 0}
    assert Buffer.dirty?(later_buffer)
    assert File.read!(later_path) == "later"
  end

  test "successful :wqa saves every current-workspace dirty buffer and invokes shutdown", %{
    tmp_dir: root
  } do
    first_path = Path.join(root, "first.txt")
    second_path = Path.join(root, "second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = Buffer.insert_text(second_buffer, " edited")

    send_ex_sync(ctx, "wqa")

    assert File.read!(first_path) == " editedfirst"
    assert File.read!(second_path) == " editedsecond"
    refute Buffer.dirty?(first_buffer)
    refute Buffer.dirty?(second_buffer)
    assert_received {:shutdown, 0}
  end

  test "successful :wqa saves dirty inactive-tab-only buffer and invokes shutdown", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")

    send_ex_sync(ctx, "wqa")

    assert File.read!(inactive_path) == " editedinactive"
    refute Buffer.dirty?(inactive_buffer)
    assert_received {:shutdown, 0}
  end

  test "native clean quit proceeds through the editor input handler without a prompt" do
    ctx = start_editor("")
    assert {:ok, event} = Protocol.decode_event(<<0x0D, 10::32>>)

    send(ctx.editor, {:minga_input, event})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 10}
    assert_received {:shutdown, 0}
  end

  test "native dirty quit ignores confirm_quit false and Cancel preserves the buffer" do
    options = start_supervised!({Options, name: nil})
    assert {:ok, false} = Options.set(options, :confirm_quit, false)

    state = TestHelpers.base_state(content: "draft", rendering: :disabled)
    state = %{state | interaction: MingaEditor.State.Interaction.new(options_server: options)}
    state = install_lifecycle_port(state, lifecycle_port(self(), [:accepted, :accepted]))
    buffer = state.workspace.buffers.active
    :ok = Buffer.insert_text(buffer, " changed")

    state = BufferManagement.handle_application_quit_request(state, 11)
    assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 11::32, 0, _::binary>>}
    assert state.session.application_quit == {:awaiting_decision, 11}
    assert %QuitPrompt{origin: {:application, 11}, unsaved: 1} = state.session.pending_quit
    refute_received {:shutdown, 0}

    state = BufferManagement.execute(state, :quit_prompt_cancel)
    assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 11::32, 2, _::binary>>}
    assert state.session.application_quit == :idle
    assert state.session.pending_quit == nil
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == " changeddraft"
    refute_received {:shutdown, 0}
  end

  test "native quit inventories dirty inactive buffers", %{tmp_dir: root} do
    active_path = Path.join(root, "native-active.txt")
    inactive_path = Path.join(root, "native-inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "native-inactive.txt")

    state = BufferManagement.handle_application_quit_request(state, 12)

    assert state.session.application_quit == {:awaiting_decision, 12}
    assert Buffer.dirty?(inactive_buffer)
    refute_received {:shutdown, 0}
  end

  test "native quit shows the quit prompt only once Needs decision is delivered under backpressure" do
    {state, buffer} = native_quit_state("draft", [:unwritable, :accepted, :accepted])
    :ok = Buffer.insert_text(buffer, " changed")

    state = BufferManagement.handle_application_quit_request(state, 31)

    assert state.session.application_quit == {:responding, 31, :inventory, :needs_decision}

    # The prompt waits until the frontend has Needs decision, so no answer can arrive before the request waits for it.
    assert state.session.pending_quit == nil
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}

    state =
      BufferManagement.retry_application_quit_response(state, 31, :needs_decision, 1, "", "")

    assert state.session.application_quit == {:awaiting_decision, 31}
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert %QuitPrompt{origin: {:application, 31}} = state.session.pending_quit

    state = BufferManagement.execute(state, :quit_prompt_cancel)

    assert state.session.pending_quit == nil
    assert state.session.application_quit == :idle
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert Buffer.dirty?(buffer)
    refute_received {:shutdown, 0}
  end

  test "native quit replies Cancelled without replacing a foreground modal or editor quit prompt" do
    for owner <- [:picker, :prompt, :conflict, :editor_quit] do
      {state, buffer} = native_quit_state("draft")
      :ok = Buffer.insert_text(buffer, " changed")
      state = open_quit_blocker(state, owner)

      if owner == :editor_quit do
        assert %QuitPrompt{origin: :editor} = state.session.pending_quit
      else
        assert {^owner, _} = state.shell_runtime.state.modal
      end

      after_quit = BufferManagement.handle_application_quit_request(state, 41)

      assert_receive {:lifecycle_attempt, :accepted,
                      <<0x1A, _payload_size::16, 41::32, 2, _::binary>>}

      assert after_quit.session.application_quit == :idle
      assert after_quit.session.pending_quit == state.session.pending_quit
      assert after_quit.shell_runtime.state.modal == state.shell_runtime.state.modal
      refute_received {:shutdown, 0}
    end
  end

  test "native quit sends Cancelled instead of retrying Needs decision under a picker" do
    {state, buffer} = native_quit_state("draft", [:unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " changed")
    state = BufferManagement.handle_application_quit_request(state, 42)

    assert_receive {:lifecycle_attempt, :unwritable,
                    <<0x1A, _payload_size::16, 42::32, 0, _::binary>>}

    blocked = open_quit_blocker(state, :picker)

    after_retry =
      BufferManagement.retry_application_quit_response(blocked, 42, :needs_decision, 1, "", "")

    assert_receive {:lifecycle_attempt, :accepted,
                    <<0x1A, _payload_size::16, 42::32, 2, _::binary>>}

    assert after_retry.shell_runtime.state.modal == blocked.shell_runtime.state.modal
    assert after_retry.session.application_quit == :idle
    assert after_retry.session.pending_quit == nil
  end

  test "a disk conflict supersedes native quit and retries its Cancelled response" do
    {state, buffer} = native_quit_state("draft", [:accepted, :unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " changed")
    state = BufferManagement.handle_application_quit_request(state, 43)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 43::32, 0, _::binary>>}

    blocked = open_quit_blocker(state, :conflict)
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::16, 43::32, 2, _::binary>>}
    assert blocked.session.pending_quit == nil

    after_retry =
      BufferManagement.retry_application_quit_response(blocked, 43, :cancelled, 0, "", "")

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 43::32, 2, _::binary>>}
    assert after_retry.session.application_quit == :idle
    assert {:conflict, _} = after_retry.shell_runtime.state.modal
    assert Buffer.dirty?(buffer)
  end

  test "a conflict cancels a native quit even when it closes before the old response retry" do
    {state, buffer} = native_quit_state("draft", [:unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " changed")
    state = BufferManagement.handle_application_quit_request(state, 44)

    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::16, 44::32, 0, _::binary>>}

    resolved =
      state
      |> open_quit_blocker(:conflict)
      |> ModalWorkflow.resolve_conflict(buffer)

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 44::32, 2, _::binary>>}
    assert resolved.session.application_quit == :idle

    assert BufferManagement.retry_application_quit_response(
             resolved,
             44,
             :needs_decision,
             1,
             "",
             ""
           ) ==
             resolved

    refute_received {:lifecycle_attempt, _, _}
  end

  test "retrying Needs decision delivers the rendered quit prompt frame to the frontend" do
    ctx = start_editor("draft", rendering: :enabled)
    :ok = Buffer.insert_text(active_buffer(ctx), " changed")
    proxy = lifecycle_and_render_port(self(), ctx.port, [:unwritable, :accepted])

    :sys.replace_state(ctx.editor, &install_lifecycle_port(&1, proxy))

    assert {:ok, event} = Protocol.decode_event(<<0x0D, 45::32>>)
    send(ctx.editor, {:minga_input, event})

    assert_receive {:lifecycle_attempt, :unwritable,
                    <<0x1A, _payload_size::16, 45::32, 0, 1::16, _::binary>>}

    assert_receive {:lifecycle_attempt, :accepted,
                    <<0x1A, _payload_size::16, 45::32, 0, 1::16, _::binary>>}

    wait_until_screen(ctx, fn ->
      case Minga.Test.HeadlessPort.minibuffer(ctx.port) do
        %{visible?: true, prompt: prompt} -> prompt =~ "unsaved"
        _other -> false
      end
    end)

    assert %QuitPrompt{origin: {:application, 45}} = editor_state(ctx).session.pending_quit
  end

  test "native clean quit re-inventories buffers before retrying Proceeding admission" do
    {state, buffer} = native_quit_state("clean", [:unwritable, :accepted, :accepted])
    state = BufferManagement.handle_application_quit_request(state, 32)

    assert state.session.application_quit == {:responding, 32, :inventory, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}

    :ok = Buffer.insert_text(buffer, " changed")

    state =
      BufferManagement.retry_application_quit_response(
        state,
        32,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:awaiting_decision, 32}
    assert %QuitPrompt{origin: {:application, 32}, unsaved: 1} = state.session.pending_quit

    assert_receive {:lifecycle_attempt, :accepted,
                    <<0x1A, _payload_size::16, 32::32, 0, _::binary>>}

    refute_received {:shutdown, 0}

    state = BufferManagement.execute(state, :quit_prompt_discard)

    assert state.session.application_quit == {:proceeding, 32}
    assert state.workspace.editing.mode == :normal
    assert state.workspace.editing.mode_state == Minga.Mode.initial_state()
    assert state.workspace.editing.reg.active == ""
    assert state.workspace.editing.change_recorder.pending_keys == []
    assert_received {:shutdown, 0}
  end

  test "DecideQuit discard from pending :normal clears count, leader, register, and change recorder" do
    base = TestHelpers.base_state(content: "original", rendering: :disabled)
    :ok = Buffer.insert_text(base.workspace.buffers.active, " edited")
    dirty_mode_state = %{base.workspace.editing.mode_state | count: 4, pending: {:mark, :set}}

    dirty_vim =
      base.workspace.editing
      |> MingaEditor.VimState.set_mode_state(dirty_mode_state)
      |> MingaEditor.VimState.set_registers(
        MingaEditor.State.Registers.set_active(base.workspace.editing.reg, "a")
      )

    dirty_state = %{
      base
      | workspace: MingaEditor.Session.State.set_editing(base.workspace, dirty_vim)
    }

    discarded =
      dirty_state
      |> BufferManagement.execute(:quit)
      |> BufferManagement.execute(:quit_prompt_discard)

    assert discarded.workspace.editing.mode == :normal
    assert discarded.workspace.editing.mode_state == Minga.Mode.initial_state()
    assert discarded.workspace.editing.reg.active == ""
    assert discarded.workspace.editing.change_recorder.pending_keys == []
    assert_received {:shutdown, 0}
  end

  test "native Save re-saves buffers changed before retrying Proceeding admission", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-save-backpressure.txt")
    File.write!(path, "original")
    {state, buffer} = file_quit_state(path, [:accepted, :unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " first")

    state = BufferManagement.handle_application_quit_request(state, 38)
    assert state.session.application_quit == {:awaiting_decision, 38}
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}

    state = BufferManagement.execute(state, :quit_prompt_save)
    assert state.session.application_quit == {:responding, 38, :save, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}

    :ok = Buffer.insert_text(buffer, " second")
    assert Buffer.dirty?(buffer)

    state =
      BufferManagement.retry_application_quit_response(
        state,
        38,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:proceeding, 38}
    refute Buffer.dirty?(buffer)
    assert File.read!(path) == Buffer.content(buffer)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert_received {:shutdown, 0}
  end

  test "native Discard preserves authorization while Proceeding admission is retried", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-discard-backpressure.txt")
    File.write!(path, "original")
    {state, buffer} = file_quit_state(path, [:accepted, :unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " first")

    state = BufferManagement.handle_application_quit_request(state, 39)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    state = BufferManagement.execute(state, :quit_prompt_discard)

    assert state.session.application_quit == {:responding, 39, :discard, :proceeding}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}
    refute_received {:shutdown, 0}

    :ok = Buffer.insert_text(buffer, " second")

    state =
      BufferManagement.retry_application_quit_response(
        state,
        39,
        :proceeding,
        0,
        "",
        ""
      )

    assert state.session.application_quit == {:proceeding, 39}
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::binary>>}
    assert_received {:shutdown, 0}
  end

  test "backpressured Needs decision retry re-inventories after auto-save and preserves clean wait requests",
       %{tmp_dir: root} do
    path = Path.join(root, "autosave-backpressure.txt")
    File.write!(path, "original")
    {state, buffer} = file_quit_state(path, [:unwritable, :accepted])
    :ok = Buffer.insert_text(buffer, " edited")

    request_id = "wait-clean-retry-#{System.unique_integer([:positive])}"
    :ok = WaitRequests.register(buffer, path, request_id, self())

    state = BufferManagement.handle_application_quit_request(state, 40)
    assert state.session.application_quit == {:responding, 40, :inventory, :needs_decision}
    assert_receive {:lifecycle_attempt, :unwritable, <<0x1A, _::binary>>}

    # Auto-save writes and cleans the buffer before the retry is handled.
    :ok = Buffer.save(buffer)
    refute Buffer.dirty?(buffer)

    state =
      BufferManagement.retry_application_quit_response(state, 40, :needs_decision, 1, "", "")

    assert state.session.application_quit == {:proceeding, 40}
    assert state.session.pending_quit == nil

    # Frontend receives Proceeding (outcome byte 1), never Discard cancellation
    assert_receive {:lifecycle_attempt, :accepted,
                    <<0x1A, _payload_size::16, 40::32, 1, _::binary>>}

    assert_receive %WaitRequestCompletion{
      request_id: ^request_id,
      outcome: :accepted
    }

    assert_received {:shutdown, 0}
  end

  test "disconnected transport cancels without a prompt, and cancels a clean quit, without shutdown" do
    dirty_state =
      TestHelpers.base_state(content: "draft", rendering: :disabled, port_manager: nil)

    :ok = Buffer.insert_text(dirty_state.workspace.buffers.active, " changed")

    dirty_state = BufferManagement.handle_application_quit_request(dirty_state, 33)
    assert dirty_state.session.pending_quit == nil
    dirty_state = BufferManagement.execute(dirty_state, :quit_prompt_discard)

    assert dirty_state.session.application_quit == :idle
    assert state_notice_message(dirty_state) =~ "frontend communication is unavailable"
    refute_received {:shutdown, 0}

    clean_state =
      TestHelpers.base_state(content: "clean", rendering: :disabled, port_manager: nil)

    clean_state = BufferManagement.handle_application_quit_request(clean_state, 34)

    assert clean_state.session.application_quit == :idle
    assert state_notice_message(clean_state) =~ "frontend communication is unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save refuses an untitled buffer and permits retry" do
    {state, buffer} = native_quit_state("draft")
    :ok = Buffer.insert_text(buffer, " changed")
    state = BufferManagement.handle_application_quit_request(state, 13)
    state = BufferManagement.handle_application_quit_decision(state, 13, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert state_notice_message(state) =~ "A destination is required"
    refute_received {:shutdown, 0}

    retried = BufferManagement.handle_application_quit_request(state, 14)
    assert retried.session.application_quit == {:awaiting_decision, 14}
  end

  test "native Save writes every dirty buffer before orderly shutdown", %{tmp_dir: root} do
    first_path = Path.join(root, "native-first.txt")
    second_path = Path.join(root, "native-second.txt")
    File.write!(first_path, "first")
    File.write!(second_path, "second")

    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = MingaEditor.open_file(ctx.editor, second_path)
    second_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")
    :ok = Buffer.insert_text(second_buffer, " edited")

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 15)
    state = BufferManagement.handle_application_quit_decision(state, 15, :save)

    assert state.session.application_quit == {:proceeding, 15}
    assert File.read!(first_path) == " editedfirst"
    assert File.read!(second_path) == " editedsecond"
    refute Buffer.dirty?(first_buffer)
    refute Buffer.dirty?(second_buffer)
    assert_received {:shutdown, 0}
  end

  test "native Save waits for asynchronous formatting response before shutdown", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-async.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 20::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 20::32, 0>>)
    assert {:ok, duplicate_discard} = Protocol.decode_event(<<0x0E, 20::32, 1>>)
    assert {:ok, duplicate_cancel} = Protocol.decode_event(<<0x0E, 20::32, 2>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 20}
    send(ctx.editor, {:minga_input, save})

    assert_receive {:format_request, ref, _caller}
    send(ctx.editor, {:minga_input, duplicate_discard})
    send(ctx.editor, {:minga_input, duplicate_cancel})
    assert editor_state(ctx).session.application_quit == {:saving, 20}
    refute_received {:shutdown, 0}
    assert File.read!(path) == "original"

    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 20}
    assert File.read!(path) == " editedoriginal"
    assert_received {:shutdown, 0}
  end

  test "native Save canceled by a disk conflict drops A's delayed LSP formatter reply and keeps A unchanged",
       %{tmp_dir: root} do
    path_a = Path.join(root, "native-conflict-delayed-a.txt")
    path_b = Path.join(root, "native-conflict-delayed-b.txt")
    File.write!(path_a, "original A")
    File.write!(path_b, "original B")
    ctx = start_editor("original A", file_path: path_a)
    buf_a = active_buffer(ctx)
    proxy = lifecycle_and_render_port(self(), ctx.port, [:accepted, :accepted])
    :sys.replace_state(ctx.editor, &install_lifecycle_port(&1, proxy))

    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buf_a, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buf_a) end)
    assert {:ok, _previous} = BufferProcess.set_option(buf_a, :format_on_save, true)

    assert :ok = MingaEditor.open_file(ctx.editor, path_b)
    buf_b = active_buffer(ctx)
    :ok = Buffer.insert_text(buf_a, " edited")
    :ok = Buffer.insert_text(buf_b, " dirty")
    expected_a = Buffer.content(buf_a)

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 20::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 20::32, 0>>)
    send(ctx.editor, {:minga_input, request})

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 20::32, 0, _::binary>>}
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 20}
    send(ctx.editor, {:minga_input, save})

    assert_receive {:format_request, ref, _caller}
    assert editor_state(ctx).session.application_quit == {:saving, 20}
    assert File.read!(path_a) == "original A"

    # A disk conflict on file B supersedes and cancels the native quit while A is formatting.
    File.write!(path_b, "disk B")

    send(
      ctx.editor,
      {:minga_event, :buffer_save_conflict,
       %Minga.Events.BufferSaveConflictEvent{
         buffer: buf_b,
         path: path_b,
         reason: :file_changed
       }}
    )

    assert_receive {:cancel_request, ^ref}
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 20::32, 2, _::binary>>}

    canceled_state = editor_state(ctx)
    assert canceled_state.session.application_quit == :idle
    assert {:conflict, %Conflict{buffer: ^buf_b}} = canceled_state.shell_runtime.state.modal
    assert MingaEditor.State.LSP.fetch_format(canceled_state.lsp, ref) == :error

    # Deliver A's delayed successful formatter reply without changing A's buffer snapshot.
    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => String.length(expected_a)}
        },
        "newText" => "FORMATTED A"
      }
    ]

    send(ctx.editor, {:lsp_response, ref, {:ok, edits}})
    after_reply = editor_state(ctx)

    assert after_reply.session.application_quit == :idle
    assert {:conflict, %Conflict{buffer: ^buf_b}} = after_reply.shell_runtime.state.modal
    assert Buffer.content(buf_a) == expected_a
    assert Buffer.dirty?(buf_a)
    assert File.read!(path_a) == "original A"
    assert File.read!(path_b) == "disk B"
    refute_received {:shutdown, 0}
  end

  test "native Save canceled by a disk conflict cancels external formatting and drops stale edits",
       %{tmp_dir: root} do
    path_a = Path.join(root, "native-ext-a.ex")
    path_b = Path.join(root, "native-ext-b.ex")
    File.write!(path_a, "a = 1\n")
    File.write!(path_b, "b = 1\n")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, packet: :line, active: false])

    {:ok, tcp_port} = :inet.port(listener)
    formatter_opts = private_formatter_opts(barrier_formatter_command(tcp_port))

    tasks = start_supervised!(Task.Supervisor)

    scheduler =
      start_supervised!({MingaEditor.EffectScheduler, task_supervisor: tasks, observer: self()})

    ctx = start_editor("a = 1\n", [file_path: path_a] ++ formatter_opts)
    :ok = MingaEditor.EffectScheduler.attach(scheduler, self())
    buf_a = active_buffer(ctx)
    assert {:ok, _previous} = BufferProcess.set_option(buf_a, :format_on_save, true)
    assert :ok = MingaEditor.open_file(ctx.editor, path_b)
    buf_b = active_buffer(ctx)

    :ok = Buffer.insert_text(buf_a, "# edited\n")
    :ok = Buffer.insert_text(buf_b, "# dirty B\n")
    expected_a = Buffer.content(buf_a)
    identity_a = Buffer.file_sync_revision(buf_a)
    port = lifecycle_port(self(), [:accepted, :accepted])

    state =
      ctx
      |> editor_state()
      |> install_lifecycle_port(port)
      |> Map.put(:effect_scheduler, scheduler)

    state = BufferManagement.handle_application_quit_request(state, 21)
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 21::32, 0, _::binary>>}

    saving = BufferManagement.handle_application_quit_decision(state, 21, :save)
    assert saving.session.application_quit == {:saving, 21}

    assert_receive {:effect_lifecycle,
                    %MingaEditor.Effect.Outcome{
                      value: :running,
                      request:
                        %MingaEditor.Effect.Request{
                          handler: MingaEditor.Effects.ExternalFormat,
                          resource: {:buffer, ^buf_a}
                        } = request
                    }}

    assert {:ok, socket} = :gen_tcp.accept(listener, wait_timeout())
    assert {:ok, "ready\n"} = :gen_tcp.recv(socket, 0, wait_timeout())
    assert MingaEditor.EffectScheduler.active?(scheduler, MingaEditor.Effects.ExternalFormat)

    canceled =
      ModalWorkflow.open(saving, {:conflict, Conflict.new(buf_b, path_b)})

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 21::32, 2, _::binary>>}

    assert_receive {:effect_result, ^scheduler,
                    %MingaEditor.Effect.Outcome{
                      value: {:canceled, :requested},
                      request: ^request
                    } = canceled_outcome}

    assert :ok = MingaEditor.EffectScheduler.claim(scheduler, canceled_outcome)

    {canceled, final_canceled} =
      MingaEditor.Effects.ExternalFormat.apply(canceled, canceled_outcome)

    :ok = MingaEditor.EffectScheduler.finalize(scheduler, final_canceled)

    # EOF releases the formatter if it survived task cancellation. Wait for it to close its end.
    _ = :gen_tcp.shutdown(socket, :write)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, wait_timeout())

    refute MingaEditor.EffectScheduler.active?(scheduler, MingaEditor.Effects.ExternalFormat)
    assert canceled.session.application_quit == :idle

    # Even if a completed external formatter outcome is applied directly, it neither edits nor saves A.
    result =
      MingaEditor.Effects.ExternalFormatResult.new(
        buf_a,
        identity_a,
        "FORMATTED = 2\n",
        "native-ext-a.ex",
        ""
      )

    completed_outcome = MingaEditor.Effect.Outcome.completed(request, result)

    {after_external, %MingaEditor.Effect.Outcome{value: {:stale, :owner_canceled}}} =
      MingaEditor.Effects.ExternalFormat.apply(canceled, completed_outcome)

    assert Buffer.content(buf_a) == expected_a
    assert File.read!(path_a) == "a = 1\n"
    assert File.read!(path_b) == "b = 1\n"

    # Even calling continue_after_format directly refuses the canceled :quit_save chain.
    after_continue =
      BufferManagement.continue_after_format(
        after_external,
        request.effect.continuation,
        {:committed, identity_a},
        expected_snapshot: identity_a
      )

    assert after_continue.session.application_quit == :idle
    assert Buffer.content(buf_a) == expected_a
    assert File.read!(path_a) == "a = 1\n"
    assert File.read!(path_b) == "b = 1\n"
    refute_received {:shutdown, 0}
  end

  test "native Save cancels when an LSP edit arrives after a newer user edit", %{tmp_dir: root} do
    path = Path.join(root, "native-stale-format.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 20::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 20::32, 0>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 20}
    send(ctx.editor, {:minga_input, save})
    assert_receive {:format_request, ref, _caller}

    :ok = Buffer.insert_text(buffer, " newer")
    current = Buffer.content(buffer)

    edits = [
      %{
        "range" => %{
          "start" => %{"line" => 0, "character" => 0},
          "end" => %{"line" => 0, "character" => 7}
        },
        "newText" => "FORMATTED"
      }
    ]

    send(ctx.editor, {:lsp_response, ref, {:ok, edits}})
    state = editor_state(ctx)

    refute state.session.application_quit == {:proceeding, 20}
    assert Buffer.content(buffer) == current
    assert File.read!(path) == "original"
    refute_received {:shutdown, 0}
  end

  test "native Save does not write or quit after a pending format's file is retargeted", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-retarget.txt")
    renamed = Path.join(root, "native-retargeted.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")
    version = Buffer.version(buffer)

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 20::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 20::32, 0>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 20}
    send(ctx.editor, {:minga_input, save})
    assert_receive {:format_request, ref, _caller}

    File.rename!(path, renamed)
    assert :ok = Buffer.retarget_path(buffer, renamed)
    assert Buffer.version(buffer) == version

    send(ctx.editor, {:lsp_response, ref, {:ok, []}})
    state = editor_state(ctx)

    refute state.session.application_quit == {:proceeding, 20}
    assert Buffer.content(buffer) == " editedoriginal"
    assert File.read!(renamed) == "original"
    refute_received {:shutdown, 0}
  end

  test "native Save cancels when the configured formatter executable is missing", %{
    tmp_dir: root
  } do
    path = Path.join(root, "native-missing-formatter.ex")
    {state, buffer} = native_format_refusal_state(path, "minga-missing-formatter-for-quit-test")
    state = BufferManagement.handle_application_quit_request(state, 35)
    state = BufferManagement.handle_application_quit_decision(state, 35, :save)
    assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 35::32, 3, _::binary>>}

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"

    assert state_notice_message(state) =~
             "formatter not found: minga-missing-formatter-for-quit-test"

    refute_received {:shutdown, 0}
  end

  test "native Save cancels when the formatter scheduler is unavailable", %{tmp_dir: root} do
    path = Path.join(root, "native-unavailable-scheduler.ex")
    {state, buffer} = native_format_refusal_state(path, "cat")
    state = BufferManagement.handle_application_quit_request(state, 36)
    state = BufferManagement.handle_application_quit_decision(state, 36, :save)
    assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 36::32, 3, _::binary>>}

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert state_notice_message(state) =~ "formatter scheduler unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save cancels when the formatter scheduler rejects admission", %{tmp_dir: root} do
    path = Path.join(root, "native-rejected-format.ex")
    {state, buffer} = native_format_refusal_state(path, "cat")

    # A live scheduler with no Editor owner rejects admission.
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({MingaEditor.EffectScheduler, task_supervisor: tasks})

    state = %{state | effect_scheduler: scheduler}
    state = BufferManagement.handle_application_quit_request(state, 37)
    state = BufferManagement.handle_application_quit_decision(state, 37, :save)
    assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 37::32, 3, _::binary>>}

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "original"
    assert state_notice_message(state) =~ "format was not scheduled: owner_unavailable"
    refute_received {:shutdown, 0}
  end

  test "native Save includes a dirty buffer opened while the chooser is pending", %{tmp_dir: root} do
    first_path = Path.join(root, "native-chooser-first.txt")
    replacement_path = Path.join(root, "native-chooser-replacement.txt")
    File.write!(first_path, "first")
    File.write!(replacement_path, "replacement")
    ctx = start_editor("first", file_path: first_path)
    first_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(first_buffer, " edited")

    assert {:ok, request} = Protocol.decode_event(<<0x0D, 21::32>>)
    assert {:ok, save} = Protocol.decode_event(<<0x0E, 21::32, 0>>)
    send(ctx.editor, {:minga_input, request})
    assert editor_state(ctx).session.application_quit == {:awaiting_decision, 21}

    :ok = MingaEditor.open_file(ctx.editor, replacement_path)
    replacement_buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(replacement_buffer, " edited")
    send(ctx.editor, {:minga_input, save})
    state = editor_state(ctx)

    assert state.session.application_quit == {:proceeding, 21}
    assert File.read!(first_path) == " editedfirst"
    assert File.read!(replacement_path) == " editedreplacement"
    assert_received {:shutdown, 0}
  end

  test "native Save failure identifies the buffer and keeps every buffer open", %{tmp_dir: root} do
    path = Path.join(root, "native-conflict.txt")
    File.write!(path, "original")
    {state, buffer} = file_quit_state(path)
    :ok = Buffer.insert_text(buffer, " edited")
    File.write!(path, "external")
    state = BufferManagement.handle_application_quit_request(state, 16)
    state = BufferManagement.handle_application_quit_decision(state, 16, :save)

    assert state.session.application_quit == :idle
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == " editedoriginal"

    assert state_notice_message(state) ==
             "Quit cancelled: native-conflict.txt: file changed outside Minga"

    assert File.read!(path) == "external"
    refute_received {:shutdown, 0}
  end

  test "native Discard explicitly cancels wait requests before shutdown", %{tmp_dir: root} do
    path = Path.join(root, "native-discard.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " edited")
    request_id = "native-discard-#{System.unique_integer([:positive])}"
    :ok = WaitRequests.register(buffer, path, request_id, self())

    state = editor_state(ctx)
    state = BufferManagement.handle_application_quit_request(state, 17)
    state = BufferManagement.handle_application_quit_decision(state, 17, :discard)

    assert state.session.application_quit == {:proceeding, 17}

    assert_receive %WaitRequestCompletion{
      request_id: ^request_id,
      outcome: {:cancelled, "discarded after native quit confirmation"}
    }

    assert File.read!(path) == "original"
    assert_received {:shutdown, 0}
  end

  test "duplicate and stale native requests and decisions cannot resolve the pending attempt" do
    {state, buffer} = native_quit_state("draft")
    :ok = Buffer.insert_text(buffer, " changed")

    state = BufferManagement.handle_application_quit_request(state, 18)
    duplicate = BufferManagement.handle_application_quit_request(state, 18)
    stale_request = BufferManagement.handle_application_quit_request(duplicate, 19)

    stale_decision =
      BufferManagement.handle_application_quit_decision(stale_request, 19, :discard)

    assert duplicate.session.application_quit == {:awaiting_decision, 18}
    assert stale_request.session.application_quit == {:awaiting_decision, 18}
    assert stale_decision.session.application_quit == {:awaiting_decision, 18}
    assert Buffer.dirty?(buffer)
    refute_received {:shutdown, 0}
  end

  test ":quit_all asks for confirmation when only inactive tab inventory is dirty", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")

    result = BufferManagement.execute(state, :quit_all)

    assert %QuitPrompt{origin: :editor, unsaved: 1, working: []} = result.session.pending_quit
    refute_received {:shutdown, 0}
  end

  test "confirmed :quit_all cancels wait requests for dirty inactive tab inventory", %{
    tmp_dir: root
  } do
    active_path = Path.join(root, "active.txt")
    inactive_path = Path.join(root, "inactive.txt")
    File.write!(active_path, "active")
    File.write!(inactive_path, "inactive")

    ctx = start_editor("active", file_path: active_path)
    {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
    :ok = Buffer.insert_text(inactive_buffer, " edited")
    state = put_inactive_file_tab(ctx, inactive_buffer, "inactive.txt")
    request_id = "save-quit-test-#{System.unique_integer([:positive])}"
    :ok = WaitRequests.register(inactive_buffer, inactive_path, request_id, self())

    state =
      state
      |> BufferManagement.execute(:quit_all)
      |> BufferManagement.execute(:quit_prompt_discard)

    assert %EditorState{} = state

    assert_receive %WaitRequestCompletion{
      request_id: ^request_id,
      outcome: {:cancelled, "discarded after quit confirmation"}
    }

    assert_received {:shutdown, 0}
  end

  test "native Quit waits for paused Finish clear and proceeds only after both files settle", %{
    tmp_dir: root
  } do
    File.chmod!(root, 0o755)
    config_path = Path.join(root, "config.exs")
    gui_path = Path.join(root, "gui_settings.exs")
    File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

    File.write!(
      gui_path,
      "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
    )

    test_pid = self()
    gated_writer = spawn(fn -> paused_onboarding_writer_loop(test_pid, gui_path) end)
    opts_server = start_supervised!({Options, name: nil})
    ctx = start_editor("")
    delegate_port = Call.state(ctx.editor).frontend.port_manager
    port = lifecycle_and_render_port(test_pid, delegate_port, [:accepted])

    Call.replace_state(ctx.editor, fn st ->
      st
      |> then(fn s -> %{s | interaction: %{s.interaction | options_server: opts_server}} end)
      |> install_lifecycle_port(port)
      |> MingaEditor.Commands.Onboarding.open(
        origin: :setup,
        config_path: config_path,
        gui_settings_path: gui_path
      )
      |> MingaEditor.Commands.Onboarding.set_theme(:astrodark)
      |> MingaEditor.Commands.Onboarding.finish(writer_server: gated_writer)
    end)

    assert_receive {:paused_clear_options_called, ^gated_writer}
    assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

    # Native Quit arriving between config.exs write and gui_settings.exs clear waits for Finish.
    send(ctx.editor, {:minga_input, {:application_quit_request, 530}})
    assert Call.state(ctx.editor).session.application_quit == {:requesting, 530}
    refute_received {:shutdown, 0}
    refute_received {:lifecycle_attempt, _, _}

    # Other quit commands are also blocked while OnboardingSave is active.
    for cmd <- [:quit, :quit_all, :force_quit, :force_quit_all, :abort_quit] do
      Call.replace_state(ctx.editor, &BufferManagement.execute(&1, cmd))
      refute_received {:shutdown, 0}
      refute_received {:shutdown, 1}
    end

    # Completing Finish clears gui_settings.exs and lets the waiting native Quit proceed.
    File.write!(
      gui_path,
      "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"
    )

    send(gated_writer, {:reply_clear, :ok})

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 530::32, 1, _::binary>>}
    assert_receive {:shutdown, 0}
    assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
    refute File.read!(gui_path) =~ "set :theme"
    assert File.read!(gui_path) =~ "set :wrap, true"
  end

  test "native Quit cancels and keeps onboarding save_error visible when paused Finish clear fails",
       %{tmp_dir: root} do
    File.chmod!(root, 0o755)
    config_path = Path.join(root, "config.exs")
    gui_path = Path.join(root, "gui_settings.exs")
    original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"

    original_gui =
      "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

    File.write!(config_path, original_config)
    File.write!(gui_path, original_gui)

    test_pid = self()
    gated_writer = spawn(fn -> paused_onboarding_writer_loop(test_pid, gui_path) end)
    opts_server = start_supervised!({Options, name: nil})
    ctx = start_editor("")
    delegate_port = Call.state(ctx.editor).frontend.port_manager
    port = lifecycle_and_render_port(test_pid, delegate_port, [:accepted])

    Call.replace_state(ctx.editor, fn st ->
      st
      |> then(fn s -> %{s | interaction: %{s.interaction | options_server: opts_server}} end)
      |> install_lifecycle_port(port)
      |> MingaEditor.Commands.Onboarding.open(
        origin: :setup,
        config_path: config_path,
        gui_settings_path: gui_path
      )
      |> MingaEditor.Commands.Onboarding.set_theme(:astrodark)
      |> MingaEditor.Commands.Onboarding.finish(writer_server: gated_writer)
    end)

    assert_receive {:paused_clear_options_called, ^gated_writer}
    send(ctx.editor, {:minga_input, {:application_quit_request, 531}})
    assert Call.state(ctx.editor).session.application_quit == {:requesting, 531}

    send(gated_writer, {:reply_clear, {:error, :eacces}})

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 531::32, 2, _::binary>>}
    refute_received {:shutdown, 0}

    settled = Call.state(ctx.editor)
    assert settled.session.application_quit == :idle

    assert {:onboarding, %MingaEditor.State.Onboarding{saving?: false, save_error: save_error}} =
             settled.shell_runtime.state.modal

    assert save_error =~ "permission denied"
    assert File.read!(config_path) == original_config
    assert File.read!(gui_path) == original_gui
  end

  test "Finish refuses to start while native Quit is saving dirty buffers so Proceeding and shutdown complete without hanging",
       %{tmp_dir: root} do
    File.chmod!(root, 0o755)
    buf_path = Path.join(root, "dirty.txt")
    config_path = Path.join(root, "config.exs")
    gui_path = Path.join(root, "gui_settings.exs")
    original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"

    original_gui =
      "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

    File.write!(buf_path, "original")
    File.write!(config_path, original_config)
    File.write!(gui_path, original_gui)

    test_pid = self()

    writer =
      start_supervised!({Minga.Config.Writer, name: nil, path: gui_path, debounce_ms: 10_000})

    opts_server = start_supervised!({Options, name: nil})
    ctx = start_editor("original", file_path: buf_path)
    buffer = active_buffer(ctx)
    client = fake_lsp_client(self())
    Minga.LSP.SyncServer.put_clients(buffer, [client])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)
    assert {:ok, _previous} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    delegate_port = Call.state(ctx.editor).frontend.port_manager
    port = lifecycle_and_render_port(test_pid, delegate_port, [:accepted])

    Call.replace_state(ctx.editor, fn st ->
      st
      |> then(fn s -> %{s | interaction: %{s.interaction | options_server: opts_server}} end)
      |> install_lifecycle_port(port)
    end)

    # Start native Quit first, choose :save so Quit enters {:saving, 532}, then open Setup.
    send(ctx.editor, {:minga_input, {:application_quit_request, 532}})
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 532::32, 0, _::binary>>}
    assert Call.state(ctx.editor).session.application_quit == {:awaiting_decision, 532}

    send(ctx.editor, {:minga_input, {:application_quit_decision, 532, :save}})
    assert_receive {:format_request, ref, _caller}
    assert Call.state(ctx.editor).session.application_quit == {:saving, 532}

    # Open Setup while Quit is saving, then attempt Finish -> refused cleanly without starting OnboardingSave.
    Call.replace_state(ctx.editor, fn st ->
      st
      |> MingaEditor.Commands.Onboarding.open(
        origin: :setup,
        config_path: config_path,
        gui_settings_path: gui_path
      )
      |> MingaEditor.Commands.Onboarding.set_theme(:astrodark)
      |> MingaEditor.Commands.Onboarding.finish(writer_server: writer)
    end)

    after_blocked_finish = Call.state(ctx.editor)
    refute MingaEditor.State.Interaction.onboarding_save?(after_blocked_finish.interaction)

    assert {:onboarding, %MingaEditor.State.Onboarding{saving?: false, save_error: blocked_error}} =
             after_blocked_finish.shell_runtime.state.modal

    assert blocked_error =~ "Quit in progress"
    assert File.read!(config_path) == original_config
    assert File.read!(gui_path) == original_gui

    # Completing the outstanding buffer save delivers Proceeding and shuts down cleanly without hanging.
    send(ctx.editor, {:lsp_response, ref, {:ok, []}})

    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 532::32, 1, _::binary>>}
    assert_receive {:shutdown, 0}
    assert File.read!(buf_path) == " editedoriginal"
    assert File.read!(config_path) == original_config
    assert File.read!(gui_path) == original_gui
  end

  test "native Quit cancels cleanly without arming an unreachable QuitPrompt when Setup modal is open with dirty buffers",
       %{tmp_dir: root} do
    File.chmod!(root, 0o755)
    buf_path = Path.join(root, "dirty-under-setup.txt")
    File.write!(buf_path, "original")

    test_pid = self()
    opts_server = start_supervised!({Options, name: nil})
    ctx = start_editor("original", file_path: buf_path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " edited")

    delegate_port = Call.state(ctx.editor).frontend.port_manager
    port = lifecycle_and_render_port(test_pid, delegate_port, [:accepted])

    Call.replace_state(ctx.editor, fn st ->
      st
      |> then(fn s -> %{s | interaction: %{s.interaction | options_server: opts_server}} end)
      |> install_lifecycle_port(port)
      |> MingaEditor.Commands.Onboarding.open(
        origin: :setup,
        config_path: Path.join(root, "config.exs"),
        gui_settings_path: Path.join(root, "gui_settings.exs")
      )
    end)

    send(ctx.editor, {:minga_input, {:application_quit_request, 533}})
    assert_receive {:lifecycle_attempt, :accepted, <<0x1A, _::16, 533::32, 2, _::binary>>}
    refute_received {:shutdown, 0}

    settled = Call.state(ctx.editor)
    assert settled.session.pending_quit == nil
    assert settled.session.application_quit == :idle
    assert {:onboarding, %MingaEditor.State.Onboarding{}} = settled.shell_runtime.state.modal
  end

  test "active buffer exit is a failed :wq" do
    ctx = start_editor("")
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    monitor_ref = Process.monitor(buffer)
    :ok = GenServer.stop(buffer)
    assert_receive {:DOWN, ^monitor_ref, :process, ^buffer, _reason}

    result = BufferManagement.execute(state, {:execute_ex_command, {:save_quit, []}})

    assert %EditorState{} = result

    assert %{title: "Save failed"} =
             MingaEditor.UI.NotificationCenter.newest_error(result.feedback.notifications)

    refute_received {:shutdown, 0}
  end

  test "buffer exit stops :wqa without shutdown" do
    ctx = start_editor("")
    state = editor_state(ctx)
    buffer = state.workspace.buffers.active
    monitor_ref = Process.monitor(buffer)
    :ok = GenServer.stop(buffer)
    assert_receive {:DOWN, ^monitor_ref, :process, ^buffer, _reason}

    result = BufferManagement.execute(state, {:execute_ex_command, {:save_quit_all, []}})

    assert %EditorState{} = result
    refute_received {:shutdown, 0}
  end

  describe "quit prompt" do
    test "SPC q q, :qa and :q on the last tab quit at once when nothing is at stake" do
      for command <- [:quit_all, :quit] do
        ctx = start_editor("clean")

        state = BufferManagement.execute(editor_state(ctx), command)

        assert state.session.pending_quit == nil
        assert_received {:shutdown, 0}
      end
    end

    test ":q in a split closes the window without asking, even with unsaved text" do
      ctx = start_editor("draft")
      :ok = Buffer.insert_text(active_buffer(ctx), " changed")
      send_ex_sync(ctx, "vsplit")

      state = BufferManagement.execute(editor_state(ctx), :quit)

      assert state.session.pending_quit == nil
      assert {:leaf, _only} = state.workspace.windows.tree
      refute_received {:shutdown, 0}
    end

    test ":wq on the last window asks about another unsaved file and keeps it", %{tmp_dir: root} do
      {ctx, a_path, b_path} = two_unsaved_files(root)
      a = buffer_for_path(ctx, a_path)

      send_ex_sync(ctx, "wq")

      assert %QuitPrompt{origin: :editor, unsaved: 1} = editor_state(ctx).session.pending_quit
      assert File.read!(b_path) == "b edit\nb\n"
      assert File.read!(a_path) == "a\n"
      assert Buffer.dirty?(a)
      refute_received {:shutdown, 0}

      send_keys_sync(ctx, "<Esc>")

      assert editor_state(ctx).session.pending_quit == nil
      assert Buffer.dirty?(a)
      refute_received {:shutdown, 0}
    end

    test ":q! on the last window gives up only the file in front and asks about the others", %{
      tmp_dir: root
    } do
      {ctx, a_path, b_path} = two_unsaved_files(root)
      a = buffer_for_path(ctx, a_path)

      send_ex_sync(ctx, "q!")

      assert %QuitPrompt{origin: {:force_quit, _b}, unsaved: 1} =
               editor_state(ctx).session.pending_quit

      assert Buffer.dirty?(a)
      refute_received {:shutdown, 0}

      send_keys_sync(ctx, "s")

      assert File.read!(a_path) == "a edit\na\n"
      assert File.read!(b_path) == "b\n"
      assert_received {:shutdown, 0}
    end

    test ":q! on the last window quits at once when only the file in front is unsaved", %{
      tmp_dir: root
    } do
      path = Path.join(root, "only.txt")
      File.write!(path, "only\n")
      ctx = start_editor("only\n", file_path: path)
      :ok = Buffer.insert_text(active_buffer(ctx), "dropped ")

      send_ex_sync(ctx, "q!")

      assert editor_state(ctx).session.pending_quit == nil
      assert File.read!(path) == "only\n"
      assert_received {:shutdown, 0}
    end

    test "s saves every unsaved file, then quits", %{tmp_dir: root} do
      path = Path.join(root, "save.txt")
      other_path = Path.join(root, "other.txt")
      File.write!(path, "original")
      File.write!(other_path, "other")
      ctx = start_editor("original", file_path: path)
      :ok = Buffer.insert_text(active_buffer(ctx), "saved ")
      {:ok, other} = BufferProcess.start_link(file_path: other_path)
      :ok = Buffer.insert_text(other, "also ")
      state = put_inactive_file_tab(ctx, other, "other.txt")

      state = BufferManagement.execute(state, :quit_all)
      assert %QuitPrompt{origin: :editor, unsaved: 2} = state.session.pending_quit
      refute_received {:shutdown, 0}

      state = MingaEditor.Input.Router.route_key(state, ?s, 0)

      assert state.session.pending_quit == nil
      assert File.read!(path) == "saved original"
      assert File.read!(other_path) == "also other"
      assert_received {:shutdown, 0}
    end

    test "s cancels the quit and says why when a file cannot be saved" do
      ctx = start_editor("")
      send_ex_sync(ctx, "new")
      :ok = Buffer.insert_text(active_buffer(ctx), "untitled")

      state =
        editor_state(ctx)
        |> BufferManagement.execute(:quit_all)
        |> MingaEditor.Input.Router.route_key(?s, 0)

      assert state.session.pending_quit == nil
      assert state_notice_message(state) =~ "Quit cancelled:"
      assert state_notice_message(state) =~ "Use :w <filename> before quitting"
      assert Buffer.dirty?(active_buffer(ctx))
      refute_received {:shutdown, 0}
    end

    test "d drops your unsaved edits and quits", %{tmp_dir: root} do
      path = Path.join(root, "discard.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      :ok = Buffer.insert_text(active_buffer(ctx), "dropped ")

      state =
        editor_state(ctx)
        |> BufferManagement.execute(:quit)
        |> MingaEditor.Input.Router.route_key(?d, 0)

      assert state.session.pending_quit == nil
      assert File.read!(path) == "original"
      assert_received {:shutdown, 0}
    end

    test "esc cancels and keeps everything; other keys do nothing", %{tmp_dir: root} do
      path = Path.join(root, "cancel.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      buffer = active_buffer(ctx)
      :ok = Buffer.insert_text(buffer, "kept ")

      state = BufferManagement.execute(editor_state(ctx), :quit_all)
      prompt = state.session.pending_quit

      for key <- [?y, ?n, ?q, ?x] do
        assert MingaEditor.Input.Router.route_key(state, key, 0).session.pending_quit == prompt
      end

      assert MingaEditor.Input.Router.route_key(state, ?s, 0x02).session.pending_quit == prompt

      state = MingaEditor.Input.Router.route_key(state, 27, 0)

      assert state.session.pending_quit == nil
      assert Buffer.content(buffer) == "kept original"
      assert Buffer.dirty?(buffer)
      refute_received {:shutdown, 0}
    end

    test "each answer is a choice a click resolves, only for the prompt that offered it" do
      ctx = start_editor("draft")
      :ok = Buffer.insert_text(active_buffer(ctx), " changed")
      state = BufferManagement.execute(editor_state(ctx), :quit_all)
      %QuitPrompt{generation: generation} = state.session.pending_quit

      target = fn generation, id ->
        %MingaEditor.Target{
          surface: :command_completion,
          intent: :accept,
          generation: generation,
          item_id: id
        }
      end

      assert MingaEditor.FocusOwner.derive(state).generation == generation

      for {id, choice} <- [
            {"Save all and quit", :save},
            {"Discard and quit", :discard},
            {"Cancel", :cancel}
          ] do
        assert MingaEditor.Target.resolve(state, target.(generation, id)) ==
                 {:ok, {:quit_prompt, choice}}
      end

      assert MingaEditor.Target.resolve(state, target.(generation + 1, "Cancel")) ==
               {:error, :stale_generation}

      Call.replace_state(ctx.editor, fn _ -> state end)
      send(ctx.editor, {:minga_input, {:gui_action, target.(generation + 1, "Discard and quit")}})
      assert %QuitPrompt{} = pending_quit(ctx)

      send(ctx.editor, {:minga_input, {:gui_action, target.(generation, "Cancel")}})
      assert pending_quit(ctx) == nil
      refute_received {:shutdown, 0}
    end

    test "Minga working asks even with nothing unsaved, and names the task" do
      ctx = start_editor("clean")

      track_working_task(ctx)

      state = BufferManagement.execute(editor_state(ctx), :quit_all)

      assert %QuitPrompt{unsaved: 0, working: ["Fix the parser"]} = state.session.pending_quit

      assert QuitPrompt.question(state.session.pending_quit) =~
               "Minga is working on Fix the parser"

      refute_received {:shutdown, 0}

      native = BufferManagement.handle_application_quit_request(editor_state(ctx), 40)

      assert %QuitPrompt{origin: {:application, 40}, working: ["Fix the parser"]} =
               native.session.pending_quit

      _state = MingaEditor.Input.Router.route_key(state, ?d, 0)
      assert_received {:shutdown, 0}
    end

    test ":q! while Minga is working says its written changes stay for review" do
      ctx = start_editor("clean")

      track_working_task(ctx)

      state = BufferManagement.execute(editor_state(ctx), :force_quit)

      assert %QuitPrompt{origin: {:force_quit, _buffer}, working: ["Fix the parser"]} =
               prompt = state.session.pending_quit

      assert QuitPrompt.question(prompt) =~ "its changes stay for review next time"
      refute_received {:shutdown, 0}
    end

    test "QuitPrompt formats unsaved drafts alongside unsaved files and working tasks" do
      assert QuitPrompt.at_stake(:editor, 0, [], 0) == nil

      one = QuitPrompt.at_stake(:editor, 0, [], 1)
      assert QuitPrompt.question(one) == "Quit Minga? 1 unsaved draft"

      many = QuitPrompt.at_stake(:editor, 2, ["Fix the parser"], 3)

      assert QuitPrompt.question(many) ==
               "Quit Minga? 2 unsaved files · 3 unsaved drafts · Minga is working on Fix the parser. Minga's task stops; its changes stay for review next time."
    end

    @tag :tmp_dir
    test ":q! on home with a closed conversation's blocked draft opens it and allows discard or clear save failure",
         %{tmp_dir: dir} do
      ctx = start_editor("")
      {id, _session} = attach_closed_draft(ctx, dir, "blocked-home", "unsaved draft", :blocked)

      send_ex_sync(ctx, "q!")

      state = editor_state(ctx)

      assert %QuitPrompt{origin: {:force_quit, _}, unsaved: 0, unsaved_drafts: 1} =
               prompt = state.session.pending_quit

      assert QuitPrompt.question(prompt) == "Quit Minga? 1 unsaved draft"
      assert Conversations.focused_id(state) == id
      refute_received {:shutdown, 0}

      # Pressing esc cancels and leaves the conversation open and focused.
      send_keys_sync(ctx, "<Esc>")
      state = editor_state(ctx)
      assert state.session.pending_quit == nil
      assert Conversations.focused_id(state) == id
      refute_received {:shutdown, 0}

      # Re-prompting with :qa while focused on the conversation shows the prompt and s fails cleanly.
      send_ex_sync(ctx, "qa")
      assert %QuitPrompt{unsaved_drafts: 1} = editor_state(ctx).session.pending_quit
      send_keys_sync(ctx, "s")
      state = editor_state(ctx)
      assert state.session.pending_quit == nil
      assert state_notice_message(state) =~ "Quit cancelled: Agent draft:"
      assert Conversations.focused_id(state) == id
      refute_received {:shutdown, 0}

      # Re-prompting with :qa and pressing d discards and shuts down even though draft_save is :blocked.
      send_ex_sync(ctx, "qa")
      assert %QuitPrompt{unsaved_drafts: 1} = editor_state(ctx).session.pending_quit
      send_keys_sync(ctx, "d")
      assert_received {:shutdown, 0}
    end

    @tag :tmp_dir
    test ":q!, :qa, and :q with a saveable closed draft open it and save asynchronously on s",
         %{tmp_dir: dir} do
      for {cmd, expected_code} <- [{"q!", 0}, {"qa", 0}, {"q", 0}] do
        ctx = start_editor("")
        {id, session} = attach_closed_draft(ctx, dir, "saveable-#{cmd}", "keep me", :ready_dirty)

        send_ex_sync(ctx, cmd)

        state = editor_state(ctx)
        assert %QuitPrompt{unsaved_drafts: 1} = state.session.pending_quit
        assert Conversations.focused_id(state) == id
        refute_received {:shutdown, ^expected_code}

        send_keys_sync(ctx, "s")
        assert_receive {:shutdown, ^expected_code}

        read = make_ref()
        :ok = MingaAgent.Session.request_composer_draft(session, id, read, :read)

        assert_receive {:composer_draft_result, ^session, ^id, ^read,
                        {:ok, 1, %{text: "keep me"}}}
      end
    end

    @tag :tmp_dir
    test "native Cmd+Q with a closed draft sends needs_decision, opens it, and waits on s or proceeds on d",
         %{tmp_dir: dir} do
      {save_state, _buf} = native_quit_state("", [:accepted, :accepted])

      {id, session} =
        attach_closed_draft_to_state(save_state, dir, "native-save", "native draft", :ready_dirty)

      save_state = elem(id, 1)
      owner = elem(id, 0)

      prompted = BufferManagement.handle_application_quit_request(save_state, 91)

      assert_received {:lifecycle_attempt, :accepted,
                       <<0x1A, _::16, 91::32, 0, 1::16, _::binary>>}

      assert %QuitPrompt{origin: {:application, 91}, unsaved_drafts: 1} =
               prompted.session.pending_quit

      assert prompted.session.application_quit == {:awaiting_decision, 91}

      saving = BufferManagement.execute(prompted, :quit_prompt_save)
      assert saving.session.quit_draft_save == {{:application, 91}, [owner]}
      assert_receive {:composer_draft_result, ^session, ^owner, {^owner, _}, {:ok, 1}} = ack
      refute_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 91::32, 1, _::binary>>}

      settled =
        saving
        |> MingaEditor.Agent.DraftWorkflow.handle_result(
          session,
          owner,
          elem(elem(ack, 3), 0),
          elem(elem(ack, 3), 1),
          elem(ack, 4)
        )
        |> BufferManagement.continue_quit_draft_save(owner)

      assert settled.session.quit_draft_save == nil
      assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 91::32, 1, _::binary>>}
      assert_received {:shutdown, 0}

      # Blocked draft: s reports :save_failed; d proceeds immediately.
      {blocked_state, _buf} = native_quit_state("", [:accepted, :accepted])

      {{blocked_owner, blocked_state}, _} =
        attach_closed_draft_to_state(blocked_state, dir, "native-blocked", "stuck", :blocked)

      prompted_blocked = BufferManagement.handle_application_quit_request(blocked_state, 92)

      assert %QuitPrompt{origin: {:application, 92}, unsaved_drafts: 1} =
               prompted_blocked.session.pending_quit

      assert_received {:lifecycle_attempt, :accepted,
                       <<0x1A, _::16, 92::32, 0, 1::16, _::binary>>}

      failed = BufferManagement.execute(prompted_blocked, :quit_prompt_save)
      assert failed.session.application_quit == :idle

      assert_received {:lifecycle_attempt, :accepted,
                       <<0x1A, _::16, 92::32, 3, 1::16, _::binary>>}

      {discard_state, _buf} = native_quit_state("", [:accepted, :accepted])

      {{_discard_owner, discard_state}, _} =
        attach_closed_draft_to_state(discard_state, dir, "native-discard", "drop", :blocked)

      prompted_discard = BufferManagement.handle_application_quit_request(discard_state, 93)

      assert_received {:lifecycle_attempt, :accepted,
                       <<0x1A, _::16, 93::32, 0, 1::16, _::binary>>}

      _proceeded = BufferManagement.execute(prompted_discard, :quit_prompt_discard)
      assert_received {:lifecycle_attempt, :accepted, <<0x1A, _::16, 93::32, 1, _::binary>>}
      assert_received {:shutdown, 0}
      _ = blocked_owner
    end

    @tag :tmp_dir
    test ":q! and :qa reveal an unsaved buffer in an inactive tab when showing QuitPrompt", %{
      tmp_dir: root
    } do
      active_path = Path.join(root, "clean.txt")
      inactive_path = Path.join(root, "dirty-tab.txt")
      File.write!(active_path, "clean")
      File.write!(inactive_path, "dirty")

      ctx = start_editor("clean", file_path: active_path)
      {:ok, inactive_buffer} = BufferProcess.start_link(file_path: inactive_path)
      :ok = Buffer.insert_text(inactive_buffer, " edit")
      put_inactive_file_tab(ctx, inactive_buffer, "dirty-tab.txt")

      send_ex_sync(ctx, "qa")

      state = editor_state(ctx)
      assert %QuitPrompt{origin: :editor, unsaved: 1} = state.session.pending_quit
      assert active_buffer(ctx) == inactive_buffer
    end

    @tag :tmp_dir
    test ":q on an agent chat split closes the pane without blocking on an unconfirmed draft", %{
      tmp_dir: dir
    } do
      ctx = start_editor("clean")
      {id, _session} = attach_closed_draft(ctx, dir, "split-draft", "unsaved", :blocked)
      Call.replace_state(ctx.editor, &Conversations.open_in_split(&1, id))
      assert Conversations.focused_id(editor_state(ctx)) == id

      send_ex_sync(ctx, "q")

      state = editor_state(ctx)
      assert state.session.pending_quit == nil
      assert Conversations.focused_id(state) == nil
      refute_received {:shutdown, 0}
    end

    @tag :tmp_dir
    test "retryable draft save failure cancels editor quit and native Cmd+Q instead of looping, and ignores stale replies",
         %{tmp_dir: dir} do
      for {origin, label} <- [{:editor, "editor"}, {:native, "native"}] do
        id = "retryable-#{label}"
        {base_state, _buf} = native_quit_state("", [:accepted, :accepted])

        {{^id, state}, session} =
          attach_closed_draft_to_state(base_state, dir, id, "draft", :ready_dirty)

        prompted =
          case origin do
            :editor ->
              BufferManagement.execute(state, :quit_all)

            :native ->
              BufferManagement.handle_application_quit_request(state, 94)
          end

        saving = BufferManagement.execute(prompted, :quit_prompt_save)

        {:ok, %{ui: %{draft_save: %{request: {:saving, ref, _, _, _}}}}} =
          Conversations.fetch(saving, id)

        assert saving.session.quit_draft_save != nil

        # A stale reply for another ref must be ignored without clearing quit_draft_save.
        stale_ref = make_ref()

        assert {:noreply, still_waiting} =
                 MingaEditor.handle_info(
                   {:composer_draft_result, session, id, {id, stale_ref}, {:error, :enospc}},
                   saving
                 )

        assert still_waiting.session.quit_draft_save == saving.session.quit_draft_save
        refute_received {:shutdown, 0}

        # The matching retryable error cancels the quit cleanly instead of re-issuing save.
        assert {:noreply, failed} =
                 MingaEditor.handle_info(
                   {:composer_draft_result, session, id, {id, ref}, {:error, :enospc}},
                   still_waiting
                 )

        assert failed.session.quit_draft_save == nil
        assert state_notice_message(failed) =~ "Quit cancelled: Agent draft:"
        assert state_notice_message(failed) =~ ":enospc"
        refute_received {:shutdown, 0}

        if origin == :native do
          assert failed.session.application_quit == :idle

          assert_received {:lifecycle_attempt, :accepted,
                           <<0x1A, _::16, 94::32, 3, 1::16, _::binary>>}
        end
      end
    end

    @tag :tmp_dir
    test "quitting while a send with attachments is in flight resumes once the send settles", %{
      tmp_dir: dir
    } do
      id = "sending-with-att"

      session =
        start_supervised!(
          {MingaAgent.Session,
           session_id: id,
           session_store_dir: dir,
           provider: Minga.Test.SessionMockProvider,
           hooks_enabled?: false},
          id: {:session, id}
        )

      buffer = start_supervised!({Buffer, content: "send me"}, id: {:draft, id})
      marker = Buffer.inspection_marker(buffer)
      token = make_ref()

      attachment = {:buffer, "notes.md", "Buffer snapshot", "rev-1", :live}

      save =
        MingaEditor.Agent.DraftSave.loading({session, id}, buffer, make_ref(), marker)
        |> MingaEditor.Agent.DraftSave.loaded(0, marker, nil)
        |> Map.put(:sending, {token, "send me"})
        |> Map.put(:attachments, [attachment])

      ui =
        UIState.new()
        |> UIState.attach_prompt_buffer(buffer)
        |> UIState.project_draft_save(save)

      state =
        TestHelpers.base_state(content: "", rendering: :disabled)
        |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(session))

      prompted = BufferManagement.execute(state, :quit_all)
      assert %QuitPrompt{unsaved_drafts: 1} = prompted.session.pending_quit

      saving = BufferManagement.execute(prompted, :quit_prompt_save)
      assert saving.session.quit_draft_save == {:editor, [id]}
      refute_received {:shutdown, 0}

      request = %MingaEditor.Agent.TurnRequest{
        token: token,
        transport: :unsent,
        conversation: id,
        session: session,
        work: {:send, {:attached, id, []}, "send me", "send me"}
      }

      settled = MingaEditor.Commands.Agent.settle_turn_request(saving, request, {:ok, 1})
      assert settled.session.quit_draft_save == nil
      assert_received {:shutdown, 0}
    end

    @tag :tmp_dir
    test "revealing an unsaved buffer leaves a focused conversation when the buffer belongs to the active tab without a window",
         %{tmp_dir: root} do
      clean_path = Path.join(root, "clean.txt")
      dirty_path = Path.join(root, "hidden-dirty.txt")
      File.write!(clean_path, "clean")
      File.write!(dirty_path, "orig")

      ctx = start_editor("clean", file_path: clean_path)
      :ok = MingaEditor.open_file(ctx.editor, dirty_path)
      dirty_buf = active_buffer(ctx)
      :ok = Buffer.insert_text(dirty_buf, " edited")

      # Switch the ordinary window to clean.txt, then snapshot dirty_buf as the active tab's buffer
      # while focusing a conversation so find_window_for_buffer returns nil and find_tab_containing_buffer
      # matches tb.active_id.
      :ok = MingaEditor.open_file(ctx.editor, clean_path)

      Call.replace_state(ctx.editor, fn state ->
        tb = state.shell_runtime.state.tab_bar
        tb = TabBar.update_context(tb, tb.active_id, TabContext.snapshot(state.workspace))
        state = install_tab_bar(state, tb)

        entry =
          Conversation.new("fill-conv", UIState.new(), state.workspace.file_tree.project_root)

        state |> Conversations.open(entry) |> Conversations.open_in_split("fill-conv")
      end)

      assert Conversations.focused_id(editor_state(ctx)) == "fill-conv"

      send_ex_sync(ctx, "qa")

      state = editor_state(ctx)
      assert %QuitPrompt{origin: :editor, unsaved: 1} = state.session.pending_quit
      assert Conversations.focused_id(state) == nil
      assert active_buffer(ctx) == dirty_buf
    end

    @tag :tmp_dir
    test "file edits made while waiting for a pending draft save are saved before shutdown or cancel quit on save failure",
         %{tmp_dir: root} do
      # 1. Saved file edited while draft save is pending: late edit is written to disk before shutdown.
      path = Path.join(root, "late-edit.txt")
      File.write!(path, "original")
      ctx = start_editor("original", file_path: path)
      file_buf = active_buffer(ctx)

      {id, session} =
        attach_closed_draft(ctx, root, "late-file-draft", "draft text", :ready_dirty)

      # Put the draft save into a held in-flight :saving state so the reply arrives after the late edit.
      ref = make_ref()

      Call.replace_state(ctx.editor, fn state ->
        {:ok, conv} = Conversations.fetch(state, id)
        marker = Buffer.inspection_marker(conv.ui.panel.prompt_buffer)

        {:ok, 0, saving_draft} =
          MingaEditor.Agent.DraftSave.begin_save(conv.ui.draft_save, ref, marker)

        Conversations.put_ui(state, id, UIState.project_draft_save(conv.ui, saving_draft))
      end)

      send_ex_sync(ctx, "qa")
      assert %QuitPrompt{unsaved_drafts: 1} = editor_state(ctx).session.pending_quit

      send_keys_sync(ctx, "s")
      assert editor_state(ctx).session.quit_draft_save == {:editor, [id]}
      refute_received {:shutdown, 0}

      # User edits the file buffer while the draft save is still pending.
      :ok = Buffer.insert_text(file_buf, "late ")
      assert Buffer.dirty?(file_buf)
      assert File.read!(path) == "original"

      # Releasing the draft save reply must re-check dirty files, save late-edit.txt, then shut down.
      send(ctx.editor, {:composer_draft_result, session, id, {id, ref}, {:ok, 1}})
      Call.state(ctx.editor)

      assert File.read!(path) == "late original"
      refute Buffer.dirty?(file_buf)
      assert_received {:shutdown, 0}

      # 2. Untitled buffer dirtied while draft save is pending: quit cancels and reveals the untitled buffer.
      untitled_ctx = start_editor("")
      untitled_buf = active_buffer(untitled_ctx)

      {u_id, u_session} =
        attach_closed_draft(untitled_ctx, root, "late-untitled-draft", "draft text", :ready_dirty)

      u_ref = make_ref()

      Call.replace_state(untitled_ctx.editor, fn state ->
        {:ok, conv} = Conversations.fetch(state, u_id)
        marker = Buffer.inspection_marker(conv.ui.panel.prompt_buffer)

        {:ok, 0, saving_draft} =
          MingaEditor.Agent.DraftSave.begin_save(conv.ui.draft_save, u_ref, marker)

        Conversations.put_ui(state, u_id, UIState.project_draft_save(conv.ui, saving_draft))
      end)

      send_ex_sync(untitled_ctx, "qa")
      assert %QuitPrompt{unsaved_drafts: 1} = editor_state(untitled_ctx).session.pending_quit

      send_keys_sync(untitled_ctx, "s")
      assert editor_state(untitled_ctx).session.quit_draft_save == {:editor, [u_id]}

      :ok = Buffer.insert_text(untitled_buf, "unsaved untitled")
      assert Buffer.dirty?(untitled_buf)

      send(
        untitled_ctx.editor,
        {:composer_draft_result, u_session, u_id, {u_id, u_ref}, {:ok, 1}}
      )

      settled = editor_state(untitled_ctx)

      refute_received {:shutdown, 0}
      assert settled.session.quit_draft_save == nil
      assert state_notice_message(settled) =~ "Quit cancelled:"
      assert active_buffer(untitled_ctx) == untitled_buf
    end

    @tag :tmp_dir
    test ":qa still prompts for an unconfirmed draft when confirm_quit is false", %{tmp_dir: dir} do
      options = start_supervised!({Options, name: nil})
      assert {:ok, false} = Options.set(options, :confirm_quit, false)

      ctx = start_editor("")

      Call.replace_state(ctx.editor, fn state ->
        %{state | interaction: MingaEditor.State.Interaction.new(options_server: options)}
      end)

      {id, _session} = attach_closed_draft(ctx, dir, "confirm-false-draft", "keep me", :blocked)

      send_ex_sync(ctx, "qa")

      state = editor_state(ctx)

      assert %QuitPrompt{origin: :editor, unsaved: 0, unsaved_drafts: 1} =
               state.session.pending_quit

      assert Conversations.focused_id(state) == id
      refute_received {:shutdown, 0}
    end

    @tag :tmp_dir
    test ":qa Save fails cleanly when a ready draft belongs to a stopped local session", %{
      tmp_dir: dir
    } do
      ctx = start_editor("")

      {id, session} =
        attach_closed_draft(ctx, dir, "stopped-ready-draft", "draft text", :ready_dirty)

      ref = Process.monitor(session)
      :ok = GenServer.stop(session)
      assert_receive {:DOWN, ^ref, :process, ^session, _}

      send_ex_sync(ctx, "qa")
      assert %QuitPrompt{unsaved_drafts: 1} = editor_state(ctx).session.pending_quit

      send_keys_sync(ctx, "s")
      state = editor_state(ctx)
      assert state.session.quit_draft_save == nil

      assert state_notice_message(state) =~
               "Quit cancelled: Agent draft: agent session is unavailable"

      assert Conversations.focused_id(state) == id
      refute_received {:shutdown, 0}
    end
  end

  describe "quit with unreviewed live changes" do
    for {command, code} <- [{"qa", 0}, {"qa!", 0}, {"q!", 0}, {"cq", 1}] do
      test ":#{command} leaves Minga's written edit on disk", %{tmp_dir: root} do
        {ctx, path} = live_agent_edit_editor(root)
        send_ex_sync(ctx, unquote(command))

        assert_received {:shutdown, unquote(code)}
        assert File.read!(path) == "one\nTWO\n"
      end
    end

    test ":qa typed in agent chat navigation quits without touching the file buffer", %{
      tmp_dir: root
    } do
      path = Path.join(root, "notes.md")
      File.write!(path, "one\ntwo\n")
      ctx = start_editor("one\ntwo\n", file_path: path)
      source = active_buffer(ctx)
      state = open_conversation(ctx, "task-a")
      assert Conversations.focused_id(state) == "task-a"
      refute state.workspace.agent_ui.panel.input_focused

      send_keys_sync(ctx, ":qa<CR>")

      assert_received {:shutdown, 0}
      assert Buffer.content(source) == "one\ntwo\n"
      assert File.read!(path) == "one\ntwo\n"
    end
  end

  defp live_agent_edit_editor(root) do
    path = Path.join(root, "notes.md")
    File.write!(path, "one\ntwo\n")
    ctx = start_editor("one\ntwo\n", file_path: path)

    {:ok, view} = ProjectView.direct(root)
    view = ProjectView.attribute(view, Minga.Buffer.EditSource.minga("task", "edit"))

    {:ok, source} = ProjectView.resolve_source(view, "notes.md")

    token =
      Minga.Buffer.FileMutation.revision("one\ntwo\n", nil, {:project_view, source.source_id})

    {:ok, _receipt} =
      ProjectView.conditional_mutate(view, "notes.md", token, {:edit, [{"two", "TWO"}]})

    assert [[{:minga, "task"} | _]] = Buffer.line_authors(active_buffer(ctx), 1, 1)

    {ctx, path}
  end

  # `a.txt` and `b.txt` are both edited and unsaved, and `b.txt` is in front in the editor's only window.
  defp two_unsaved_files(root) do
    a_path = Path.join(root, "a.txt")
    b_path = Path.join(root, "b.txt")
    File.write!(a_path, "a\n")
    File.write!(b_path, "b\n")
    ctx = start_editor("a\n", file_path: a_path)
    :ok = Buffer.insert_text(active_buffer(ctx), "a edit\n")
    send_ex_sync(ctx, "e #{b_path}")
    assert Buffer.file_path(active_buffer(ctx)) == b_path
    :ok = Buffer.insert_text(active_buffer(ctx), "b edit\n")
    assert {:leaf, _only} = editor_state(ctx).workspace.windows.tree
    {ctx, a_path, b_path}
  end

  defp buffer_for_path(ctx, path) do
    Enum.find(editor_state(ctx).workspace.buffers.list, &(Buffer.file_path(&1) == path))
  end

  defp put_inactive_file_tab(ctx, buffer, label) do
    Call.replace_state(ctx.editor, fn state ->
      tb = state.shell_runtime.state.tab_bar
      {tb, tab} = TabBar.insert(tb, :file, label)

      workspace =
        MingaEditor.Session.State.set_buffers(
          state.workspace,
          %Buffers{active: buffer, list: [buffer], active_index: 0}
        )

      tb = TabBar.update_context(tb, tab.id, TabContext.snapshot(workspace))
      install_tab_bar(state, tb)
    end)
  end

  defp track_working_task(ctx) do
    session = start_supervised!({Minga.Test.StubServer, []})

    Call.replace_state(ctx.editor, fn state ->
      state
      |> TaskWorkflow.follow(session, session_id: "parser-task", title: "Fix the parser")
      |> TaskWorkflow.observe(session, {:status_changed, :thinking})
    end)
  end

  defp open_conversation(ctx, id) do
    Call.replace_state(ctx.editor, fn state ->
      entry = Conversation.new(id, UIState.new(), state.workspace.file_tree.project_root)
      state |> Conversations.open(entry) |> Conversations.open_in_split(id)
    end)
  end

  defp attach_closed_draft(ctx, dir, id, text, mode) do
    session =
      start_supervised!(
        {MingaAgent.Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
    save = build_draft_save(session, id, buffer, mode)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)
      |> MingaEditor.Agent.PromptBuffer.set_prompt_text(text)

    Call.replace_state(ctx.editor, fn state ->
      Conversations.open(state, Conversation.new(id, ui) |> Conversation.attach(session))
    end)

    {id, session}
  end

  defp attach_closed_draft_to_state(state, dir, id, text, mode) do
    session =
      start_supervised!(
        {MingaAgent.Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
    save = build_draft_save(session, id, buffer, mode)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)
      |> MingaEditor.Agent.PromptBuffer.set_prompt_text(text)

    next = Conversations.open(state, Conversation.new(id, ui) |> Conversation.attach(session))
    {{id, next}, session}
  end

  defp build_draft_save(session, id, buffer, :ready_dirty) do
    marker = Buffer.inspection_marker(buffer)

    MingaEditor.Agent.DraftSave.loading({session, id}, buffer, make_ref(), marker)
    |> MingaEditor.Agent.DraftSave.loaded(0, marker, nil)
  end

  defp build_draft_save(session, id, buffer, :blocked) do
    marker = Buffer.inspection_marker(buffer)
    ref = make_ref()

    {:ok, blocked} =
      MingaEditor.Agent.DraftSave.loading({session, id}, buffer, ref, marker)
      |> MingaEditor.Agent.DraftSave.failed(ref, :blocked)

    blocked
  end

  defp install_tab_bar(state, %TabBar{} = tb) do
    shell_state =
      TraditionalState.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  defp install_lifecycle_port(
         %{frontend: %FrontendState{} = frontend} = state,
         port_manager
       ) do
    %{state | frontend: %FrontendState{frontend | port_manager: port_manager}}
  end

  defp open_quit_blocker(state, :picker),
    do: MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.CommandSource)

  defp open_quit_blocker(state, :prompt),
    do: MingaEditor.PromptUI.open(state, MingaEditor.UI.Prompt.NewTask)

  defp open_quit_blocker(state, :conflict),
    do:
      ModalWorkflow.open(
        state,
        {:conflict, Conflict.new(state.workspace.buffers.active, "draft")}
      )

  defp open_quit_blocker(state, :editor_quit),
    do: BufferManagement.execute(state, :quit_all)

  defp lifecycle_and_render_port(parent, delegate_port, outcomes) do
    start_supervised!(
      {Task, fn -> lifecycle_and_render_port_loop(parent, delegate_port, outcomes) end},
      id: make_ref()
    )
  end

  defp lifecycle_and_render_port_loop(parent, delegate_port, [outcome | remaining]) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:lifecycle_attempt, outcome, command})
        GenServer.reply(from, outcome)
        lifecycle_and_render_port_loop(parent, delegate_port, remaining)

      {:"$gen_call", from, {:send_commands, commands}} ->
        reply = GenServer.call(delegate_port, {:send_commands, commands})
        GenServer.reply(from, reply)
        lifecycle_and_render_port_loop(parent, delegate_port, [outcome | remaining])

      {:"$gen_call", from,
       {:send_render_commands, _commands, _sent_at, _panel_binding, _drawer_binding} = request} ->
        reply = GenServer.call(delegate_port, request)
        GenServer.reply(from, reply)
        lifecycle_and_render_port_loop(parent, delegate_port, [outcome | remaining])

      {:"$gen_cast", {:hop_mark, _hop, _sent_at} = msg} ->
        GenServer.cast(delegate_port, msg)
        lifecycle_and_render_port_loop(parent, delegate_port, [outcome | remaining])

      {:"$gen_cast", {:send_commands, _commands} = msg} ->
        GenServer.cast(delegate_port, msg)
        lifecycle_and_render_port_loop(parent, delegate_port, [outcome | remaining])
    end
  end

  defp lifecycle_and_render_port_loop(parent, delegate_port, []),
    do: lifecycle_and_render_port_loop(parent, delegate_port, [:accepted])

  defp lifecycle_port(parent, outcomes) do
    start_supervised!(
      {Task, fn -> lifecycle_port_loop(parent, outcomes) end},
      id: make_ref()
    )
  end

  defp lifecycle_port_loop(parent, [outcome | remaining]) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:lifecycle_attempt, outcome, command})
        GenServer.reply(from, outcome)
        lifecycle_port_loop(parent, remaining)
    end
  end

  defp lifecycle_port_loop(parent, []), do: lifecycle_port_loop(parent, [:accepted])

  defp native_quit_state(content, outcomes \\ [:accepted]) do
    state =
      TestHelpers.base_state(content: content, rendering: :disabled)
      |> install_lifecycle_port(lifecycle_port(self(), outcomes))

    {state, state.workspace.buffers.active}
  end

  defp file_quit_state(path, outcomes \\ [:accepted]) do
    buffer =
      start_supervised!({BufferProcess, file_path: path, swap_dir: nil}, id: make_ref())

    assert {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)

    state =
      TestHelpers.base_state(buffer: buffer, rendering: :disabled)
      |> install_lifecycle_port(lifecycle_port(self(), outcomes))

    {state, buffer}
  end

  defp native_format_refusal_state(path, formatter) do
    File.write!(path, "original")
    formatter_opts = private_formatter_opts(formatter)

    buffer =
      start_supervised!({BufferProcess, [file_path: path, swap_dir: nil] ++ formatter_opts})

    assert Buffer.filetype(buffer) == :elixir
    assert {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
    :ok = Buffer.insert_text(buffer, " edited")

    state =
      TestHelpers.base_state([buffer: buffer, rendering: :disabled] ++ formatter_opts)
      |> install_lifecycle_port(lifecycle_port(self(), [:accepted, :accepted]))

    {state, buffer}
  end

  defp private_formatter_opts(formatter) do
    events = :"native_formatter_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    options = start_supervised!({Options, name: nil, events_registry: events})
    assert {:ok, _} = Options.set_for_filetype(options, :elixir, :formatter, formatter)
    assert {:ok, _} = Options.set(options, :auto_save_delay_ms, 0)
    assert {:ok, _} = Options.set(options, :clipboard, :none)
    [events_registry: events, options_server: options]
  end

  defp fake_lsp_client(parent) do
    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{"documentFormattingProvider" => true}, :utf16)
           send(parent, {:fake_lsp_client_ready, self()})
           fake_lsp_client_loop(parent)
         end},
        id: {:fake_lsp_client, make_ref()}
      )

    receive do
      {:fake_lsp_client_ready, ^client} -> client
    end
  end

  defp fake_lsp_client_loop(parent) do
    receive do
      {:admit_format_and_exit, worker, ref, context} ->
        send(worker, {:lsp_document_admitted, ref, context})

      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_lsp_client_loop(parent)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_lsp_client_loop(parent)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        fake_lsp_client_loop(parent)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_lsp_client_loop(parent)

      {:"$gen_cast",
       {:request_document_async, _uri, _buffer, _snapshot, "textDocument/formatting", _params,
        caller, ref}} ->
        send(parent, {:format_request, ref, caller})
        fake_lsp_client_loop(parent)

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
        fake_lsp_client_loop(parent)
    end
  end

  defp admit_format(ctx, buffer, client, ref) do
    send(ctx.editor, {:lsp_document_admitted, ref, format_context(buffer, client)})
  end

  defp format_context(buffer, client) do
    {path, version, sequence} = Buffer.file_sync_revision(buffer)

    %DocumentContext{
      client: client,
      buffer: buffer,
      uri: SyncServer.path_to_uri(path),
      buffer_file_path: path,
      buffer_revision: version,
      buffer_sequence: sequence,
      lsp_version: sequence + 1,
      encoding: :utf16
    }
  end

  defp state_notice_message(state) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.message(state)
  end

  # gt / gT retired with tabs (docs/design/keys.md); the tab commands stay reachable by name.
  defp run_command(%{editor: editor}, name) do
    send(editor, {:minga_input, {:gui_action, {:execute_command, name}}})
    Call.state(editor)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp barrier_formatter_command(port) do
    args = [@external_format_fixture, "stdout-first", "barrier-success", Integer.to_string(port)]
    "/bin/bash " <> Enum.map_join(args, " ", &shell_quote/1)
  end

  defp shell_quote(arg), do: "'" <> String.replace(arg, "'", "'\\''") <> "'"

  defp paused_onboarding_writer_loop(test_pid, gui_path) do
    receive do
      {:"$gen_call", from, {:preflight_clear, _names, _expected_path}} ->
        reply_paused_preflight(from, gui_path)
        paused_onboarding_writer_loop(test_pid, gui_path)

      {:"$gen_call", from, {:preflight_clear, _names, _expected_path, _opts}} ->
        reply_paused_preflight(from, gui_path)
        paused_onboarding_writer_loop(test_pid, gui_path)

      {:"$gen_call", from, {:clear_options, _names, _opts}} ->
        send(test_pid, {:paused_clear_options_called, self()})

        receive do
          {:reply_clear, result} -> GenServer.reply(from, result)
        end
    end
  end

  defp reply_paused_preflight(from, gui_path) do
    reply =
      with {:ok, target_info} <- Minga.Config.Writer.inspect_target(gui_path) do
        {pre_stamp, pre_hash} =
          case target_info do
            %{exists?: true, target_path: target_path, stat: %File.Stat{} = stat} ->
              {Minga.Project.WriteTarget.regular_stamp(stat),
               :crypto.hash(:sha256, File.read!(target_path))}

            _other ->
              {nil, nil}
          end

        {:ok,
         %{
           target_info: target_info,
           expected_bytes:
             "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n",
           write_needed?: true,
           expected_stamp: pre_stamp,
           expected_content_hash: pre_hash
         }}
      end

    GenServer.reply(from, reply)
  end
end
