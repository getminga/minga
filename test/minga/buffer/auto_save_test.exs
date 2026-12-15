defmodule Minga.Buffer.AutoSaveTest do
  @moduledoc """
  Observable auto-save behavior for file-backed buffers.

  These tests intentionally avoid asserting on debounce tokens or timer refs. The public contract is whether the buffer writes, stays dirty, and reports user-visible events.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.State, as: BufState
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Call

  @moduletag :tmp_dir
  @delay_ms 100
  @no_event_timeout 150

  test "a debounced auto-save archives the notice once in both logs", %{tmp_dir: dir} do
    unique = System.unique_integer([:positive])
    path = Path.join(dir, "auto-save-#{unique}.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)
    debug_path = Path.join(dir, "debug-#{unique}.log")
    debug_log = start_supervised!({Minga.DebugLog, path: debug_path, name: nil})

    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")

      assert_buffer_saved(path)
      assert File.read!(path) == "!hello"
      refute BufferProcess.dirty?(pid)

      Call.state(Minga.Log.MessagesBuffer)
      archive = Minga.Log.messages_buffer() |> Minga.Buffer.content()

      entry = "Auto-saved: #{Path.relative_to_cwd(path)}\n"
      assert [_] = :binary.matches(archive, entry)

      assert :ok = Minga.DebugLog.flush(debug_log)
      assert [_] = :binary.matches(File.read!(debug_path), entry)

      assert :ok = BufferProcess.insert_text(pid, "?")
      assert :ok = BufferProcess.save(pid)
      assert :ok = Minga.DebugLog.flush(debug_log)
      assert [_] = :binary.matches(File.read!(debug_path), entry)
    after
      Events.unsubscribe(:buffer_saved)
    end
  end

  test "auto-save writes the latest content after multiple edits", %{tmp_dir: dir} do
    path = Path.join(dir, "latest-content.txt")
    File.write!(path, "base")
    pid = start_buffer(file_path: path)
    assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.insert_text(pid, "A")
      assert :ok = BufferProcess.insert_text(pid, "B")

      assert_buffer_saved(path)
      assert File.read!(path) == "ABbase"
      refute BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved)
    end
  end

  test "non-file buffers do not auto-save", %{tmp_dir: dir} do
    Events.subscribe(:buffer_saved)

    try do
      for buffer_type <- [:nofile, :nowrite, :prompt, :terminal] do
        path = Path.join(dir, "#{buffer_type}.txt")
        File.write!(path, "original")
        pid = start_buffer(file_path: path, buffer_type: buffer_type, read_only: false)
        assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

        assert :ok = BufferProcess.insert_text(pid, "!")
        assert %{auto_save_timer: nil} = Call.state(pid)
        refute_received {:minga_event, :buffer_saved, %Events.BufferEvent{path: ^path}}
        assert File.read!(path) == "original"
        assert BufferProcess.dirty?(pid)
      end
    after
      Events.unsubscribe(:buffer_saved)
    end
  end

  test "auto-save delay of 0 disables auto-save", %{tmp_dir: dir} do
    path = Path.join(dir, "disabled.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")

      refute_buffer_saved(path)
      assert File.read!(path) == "hello"
      assert BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved)
    end
  end

  test "undo to a dirty version is auto-saved", %{tmp_dir: dir} do
    path = Path.join(dir, "undo-dirty.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)
    assert :ok = BufferProcess.insert_text(pid, "!")
    assert :ok = BufferProcess.save(pid)
    refute BufferProcess.dirty?(pid)

    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.undo(pid)

      assert_buffer_saved(path)
      assert File.read!(path) == "hello"
      refute BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved)
    end
  end

  test "auto-save raises a conflict prompt when a missing file appears on disk before the debounce fires",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "externally-created.txt")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:log_message)
    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "buffer")
      File.write!(path, "external")

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{
                        buffer: ^pid,
                        path: ^path,
                        reason: :file_changed
                      }}

      assert_log_contains(
        "Auto-save paused for #{Path.relative_to_cwd(path)}: file changed on disk; force save (:w!) or reload (:e!)."
      )

      assert BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "external"
      assert BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_save_conflict)
      Events.unsubscribe(:log_message)
    end
  end

  test "auto-save raises a conflict prompt when an existing file changes before the debounce fires",
       %{tmp_dir: dir} do
    path = Path.join(dir, "externally-modified.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:log_message)
    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      File.write!(path, "HELLO")

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{
                        buffer: ^pid,
                        path: ^path,
                        reason: :file_changed
                      }}

      assert_log_contains(
        "Auto-save paused for #{Path.relative_to_cwd(path)}: file changed on disk; force save (:w!) or reload (:e!)."
      )

      assert BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "HELLO"
      assert BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_save_conflict)
      Events.unsubscribe(:log_message)
    end
  end

  test "auto-save raises a conflict prompt when an existing file is deleted before the debounce fires",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "externally-deleted.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:log_message)
    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      File.rm!(path)

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{
                        buffer: ^pid,
                        path: ^path,
                        reason: :deleted
                      }}

      assert_log_contains(
        "Auto-save paused for #{Path.relative_to_cwd(path)}: file was deleted on disk; force save (:w!) or keep."
      )

      assert BufferProcess.save_conflict_blocked?(pid)
      refute File.exists?(path)
      assert BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_save_conflict)
      Events.unsubscribe(:log_message)
    end
  end

  test "auto-save conflict blocks further debounces and resolving with force_save unblocks parked Minga edits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "parked-conflict.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      {content, version} = BufferProcess.content_with_version(pid)
      expected_rev = FileMutation.revision(content, version, {:buffer, path})
      source = Minga.Buffer.EditSource.minga("task-conflict", "step-1")

      waiting =
        Task.async(fn ->
          BufferProcess.conditional_mutate(
            pid,
            expected_rev,
            {:edit, [{"hello", "HELLO"}]},
            {:buffer, path},
            source
          )
        end)

      :sys.get_state(pid, :infinity)
      File.write!(path, "external")

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :file_changed}}

      assert BufferProcess.save_conflict_blocked?(pid)

      # Subsequent edits while blocked do not spam duplicate conflict broadcasts or re-arm auto-save.
      assert :ok = BufferProcess.insert_text(pid, "+")
      assert :sys.get_state(pid, :infinity).auto_save_timer == nil

      refute_receive {:minga_event, :buffer_save_conflict, %Events.BufferSaveConflictEvent{}},
                     @no_event_timeout

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert {:ok, _receipt} = Task.await(waiting, :infinity)
      assert File.read!(path) == "!+HELLO"
    after
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  test "auto-save deletion conflict blocks until resolved with force_save or reload", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "deleted-conflict-parked.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      {content, version} = BufferProcess.content_with_version(pid)
      expected_rev = FileMutation.revision(content, version, {:buffer, path})
      source = Minga.Buffer.EditSource.minga("task-del-conflict", "step-1")

      waiting =
        Task.async(fn ->
          BufferProcess.conditional_mutate(
            pid,
            expected_rev,
            {:edit, [{"!", "?"}]},
            {:buffer, path},
            source
          )
        end)

      :sys.get_state(pid, :infinity)
      File.rm!(path)

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :deleted}}

      assert BufferProcess.save_conflict_blocked?(pid)
      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert {:ok, _receipt} = Task.await(waiting, :infinity)
      assert File.read!(path) == "?hello"
    after
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  test "resolving an auto-save conflict with reload clears the block and runs parked Minga edits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "reload-conflict-parked.txt")
    File.write!(path, "hello world")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      {content, version} = BufferProcess.content_with_version(pid)
      expected_rev = FileMutation.revision(content, version, {:buffer, path})
      source = Minga.Buffer.EditSource.minga("task-reload-conflict", "step-1")

      waiting =
        Task.async(fn ->
          BufferProcess.conditional_mutate(
            pid,
            expected_rev,
            {:edit, [{"world", "WORLD"}]},
            {:buffer, path},
            source
          )
        end)

      :sys.get_state(pid, :infinity)
      File.write!(path, "external world")

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :file_changed}}

      assert BufferProcess.save_conflict_blocked?(pid)
      assert :ok = BufferProcess.reload(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert {:ok, _receipt} = Task.await(waiting, :infinity)
      assert File.read!(path) == "external WORLD"
    after
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  test "deleted conflict + acknowledge_disk_change keeps deletion protection on auto-save and :w",
       %{tmp_dir: dir} do
    path = Path.join(dir, "deleted-keep.txt")
    File.write!(path, "original")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict)
    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.insert_text(pid, "local ")
      File.rm!(path)
      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :deleted}}

      assert :ok = BufferProcess.acknowledge_disk_change(pid)
      assert BufferProcess.save_conflict_blocked?(pid)
      refute File.exists?(path)
      assert :sys.get_state(pid, :infinity).auto_save_timer == nil

      # Subsequent edits do not re-arm auto-save or silently recreate the deleted file.
      assert :ok = BufferProcess.insert_text(pid, "+")
      assert :sys.get_state(pid, :infinity).auto_save_timer == nil
      refute_buffer_saved(path)
      refute File.exists?(path)

      # Plain :w also refuses while deletion conflict remains unforced; :w! resolves it.
      assert {:error, :file_changed} = BufferProcess.save(pid)
      refute File.exists?(path)

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "local +original"
    after
      Events.unsubscribe(:buffer_saved)
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  test "file_changed + acknowledge_disk_change pauses auto-save instead of looping conflicts", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "changed-keep.txt")
    File.write!(path, "original")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)
    saved_state = Call.state(pid)
    saved_mtime = BufState.mtime(saved_state)
    saved_size = BufState.file_size(saved_state)

    Events.subscribe(:buffer_save_conflict)

    try do
      assert :ok = BufferProcess.insert_text(pid, "local ")
      File.write!(path, "external modification")
      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :file_changed}}

      assert :ok = BufferProcess.acknowledge_disk_change(pid)
      assert BufferProcess.save_conflict_blocked?(pid)
      ack_state = Call.state(pid)
      assert ack_state.auto_save_timer == nil
      assert BufState.mtime(ack_state) == saved_mtime
      assert BufState.file_size(ack_state) == saved_size
      assert :conflict = BufferProcess.reconcile_disk_change(pid, path, :bulk)

      # Edits while keeping local state do not re-arm auto-save or reopen the prompt in a loop.
      assert :ok = BufferProcess.insert_text(pid, "more ")
      assert Call.state(pid).auto_save_timer == nil

      refute_receive {:minga_event, :buffer_save_conflict, %Events.BufferSaveConflictEvent{}},
                     @no_event_timeout

      assert {:error, :file_changed} = BufferProcess.save(pid)
      assert File.read!(path) == "external modification"
      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "local more original"
    after
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  test "uncreated file + external creation + acknowledge_disk_change keeps baseline nil and blocks auto-save and :w",
       %{tmp_dir: dir} do
    path = Path.join(dir, "uncreated-keep.txt")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict)
    Events.subscribe(:buffer_saved)

    try do
      assert :ok = BufferProcess.insert_text(pid, "buffer ")
      File.write!(path, "external")
      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :file_changed}}

      assert :ok = BufferProcess.acknowledge_disk_change(pid)
      assert BufferProcess.save_conflict_blocked?(pid)

      ack_state = Call.state(pid)
      assert BufState.mtime(ack_state) == nil
      assert BufState.file_size(ack_state) == nil
      assert BufState.file_hash(ack_state) == nil
      assert ack_state.auto_save_timer == nil

      # Neither auto-save nor plain :w can overwrite the externally created file.
      assert :ok = BufferProcess.insert_text(pid, "more")
      assert Call.state(pid).auto_save_timer == nil
      refute_buffer_saved(path)
      assert File.read!(path) == "external"

      assert {:error, :file_changed} = BufferProcess.save(pid)
      assert File.read!(path) == "external"

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "buffer more"
    after
      Events.unsubscribe(:buffer_saved)
      Events.unsubscribe(:buffer_save_conflict)
    end
  end

  defp start_buffer(opts) do
    start_supervised!({BufferProcess, opts}, id: {:buffer, make_ref()})
  end

  defp assert_log_contains(text) do
    receive do
      {:minga_event, :log_message, %LogMessageEvent{text: message}} ->
        if String.contains?(message, text) do
          :ok
        else
          assert_log_contains(text)
        end
    after
      wait_timeout() -> flunk("expected log message containing #{inspect(text)}")
    end
  end

  defp assert_buffer_saved(path) do
    receive do
      {:minga_event, :buffer_saved,
       %Events.BufferEvent{buffer: buffer, path: ^path, save_origin: :auto}}
      when is_pid(buffer) ->
        :ok
    after
      wait_timeout() -> flunk("expected buffer_saved event for #{inspect(path)}")
    end
  end

  defp refute_buffer_saved(path) do
    refute_receive {:minga_event, :buffer_saved, %Events.BufferEvent{path: ^path}},
                   @no_event_timeout
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
