defmodule Minga.Buffer.AutoSaveTest do
  @moduledoc """
  Observable auto-save behavior for file-backed buffers.

  A real debounce covers the saved event and logs. Cases that need exact event order deliver the Buffer’s scheduled message themselves.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.State, as: BufState
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Call

  @moduletag :tmp_dir
  @events __MODULE__.Events
  @delay_ms 1
  @controlled_delay_ms 60_000

  setup_all do
    start_supervised!({Events, name: @events})
    :ok
  end

  test "a debounced auto-save archives the notice once in both logs", %{tmp_dir: dir} do
    unique = System.unique_integer([:positive])
    path = Path.join(dir, "auto-save-#{unique}.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path, events_registry: Events.default_registry())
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

      assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)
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

    assert {:ok, @controlled_delay_ms} =
             BufferProcess.set_option(pid, :auto_save_delay_ms, @controlled_delay_ms)

    Events.subscribe(:buffer_saved, registry: @events)

    try do
      assert :ok = BufferProcess.insert_text(pid, "A")
      assert %{auto_save_token: stale} = Call.state(pid)
      assert :ok = BufferProcess.insert_text(pid, "B")
      assert %{auto_save_token: current} = Call.state(pid)
      assert is_reference(stale) and is_reference(current) and stale != current

      send(pid, {:auto_save, stale})
      assert BufferProcess.dirty?(pid)
      assert File.read!(path) == "base"
      refute_received {:minga_event, :buffer_saved, %Events.BufferEvent{path: ^path}}

      send(pid, {:auto_save, current})
      assert_buffer_saved(path)
      assert File.read!(path) == "ABbase"
      refute BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved, registry: @events)
    end
  end

  test "non-file buffers do not auto-save", %{tmp_dir: dir} do
    Events.subscribe(:buffer_saved, registry: @events)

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
      Events.unsubscribe(:buffer_saved, registry: @events)
    end
  end

  test "auto-save delay of 0 disables auto-save", %{tmp_dir: dir} do
    path = Path.join(dir, "disabled.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_saved, registry: @events)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")

      refute_buffer_saved(pid, path)
      assert File.read!(path) == "hello"
      assert BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved, registry: @events)
    end
  end

  test "undo to a dirty version is auto-saved", %{tmp_dir: dir} do
    path = Path.join(dir, "undo-dirty.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)
    assert :ok = BufferProcess.insert_text(pid, "!")
    assert :ok = BufferProcess.save(pid)
    refute BufferProcess.dirty?(pid)
    assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

    Events.subscribe(:buffer_saved, registry: @events)

    try do
      assert :ok = BufferProcess.undo(pid)

      assert_buffer_saved(path)
      assert File.read!(path) == "hello"
      refute BufferProcess.dirty?(pid)
    after
      Events.unsubscribe(:buffer_saved, registry: @events)
    end
  end

  test "auto-save raises a conflict prompt when a missing file appears on disk before the debounce fires",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "externally-created.txt")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:log_message, registry: @events)
    Events.subscribe(:buffer_save_conflict, registry: @events)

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
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
      Events.unsubscribe(:log_message, registry: @events)
    end
  end

  test "auto-save raises a conflict prompt when an existing file changes before the debounce fires",
       %{tmp_dir: dir} do
    path = Path.join(dir, "externally-modified.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:log_message, registry: @events)
    Events.subscribe(:buffer_save_conflict, registry: @events)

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
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
      Events.unsubscribe(:log_message, registry: @events)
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

    Events.subscribe(:log_message, registry: @events)
    Events.subscribe(:buffer_save_conflict, registry: @events)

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
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
      Events.unsubscribe(:log_message, registry: @events)
    end
  end

  test "auto-save conflict blocks further debounces and resolving with force_save unblocks parked Minga edits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "parked-conflict.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict, registry: @events)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      waiting = park_mutation(pid, path, {:edit, [{"hello", "HELLO"}]}, "task-conflict")

      File.write!(path, "external")

      assert {:ok, @delay_ms} = BufferProcess.set_option(pid, :auto_save_delay_ms, @delay_ms)

      assert_receive {:minga_event, :buffer_save_conflict,
                      %Events.BufferSaveConflictEvent{buffer: ^pid, reason: :file_changed}}

      assert BufferProcess.save_conflict_blocked?(pid)

      # Subsequent edits while blocked do not spam duplicate conflict broadcasts or re-arm auto-save.
      assert :ok = BufferProcess.insert_text(pid, "+")
      assert :sys.get_state(pid, :infinity).auto_save_timer == nil

      refute_received {:minga_event, :buffer_save_conflict,
                       %Events.BufferSaveConflictEvent{buffer: ^pid}}

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert {:ok, _receipt} = Task.await(waiting, :infinity)
      assert File.read!(path) == "!+HELLO"
    after
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
    end
  end

  test "auto-save deletion conflict blocks until resolved with force_save or reload", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "deleted-conflict-parked.txt")
    File.write!(path, "hello")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict, registry: @events)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      waiting = park_mutation(pid, path, {:edit, [{"!", "?"}]}, "task-del-conflict")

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
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
    end
  end

  test "resolving an auto-save conflict with reload clears the block and runs parked Minga edits",
       %{tmp_dir: dir} do
    path = Path.join(dir, "reload-conflict-parked.txt")
    File.write!(path, "hello world")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict, registry: @events)

    try do
      assert :ok = BufferProcess.insert_text(pid, "!")
      waiting = park_mutation(pid, path, {:edit, [{"world", "WORLD"}]}, "task-reload-conflict")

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
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
    end
  end

  test "deleted conflict + acknowledge_disk_change keeps deletion protection on auto-save and :w",
       %{tmp_dir: dir} do
    path = Path.join(dir, "deleted-keep.txt")
    File.write!(path, "original")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict, registry: @events)
    Events.subscribe(:buffer_saved, registry: @events)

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
      refute_buffer_saved(pid, path)
      refute File.exists?(path)

      # Plain :w also refuses while deletion conflict remains unforced; :w! resolves it.
      assert {:error, :file_changed} = BufferProcess.save(pid)
      refute File.exists?(path)

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "local +original"
    after
      Events.unsubscribe(:buffer_saved, registry: @events)
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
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

    Events.subscribe(:buffer_save_conflict, registry: @events)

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

      refute_received {:minga_event, :buffer_save_conflict,
                       %Events.BufferSaveConflictEvent{buffer: ^pid}}

      assert {:error, :file_changed} = BufferProcess.save(pid)
      assert File.read!(path) == "external modification"
      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "local more original"
    after
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
    end
  end

  test "uncreated file + external creation + acknowledge_disk_change keeps baseline nil and blocks auto-save and :w",
       %{tmp_dir: dir} do
    path = Path.join(dir, "uncreated-keep.txt")
    pid = start_buffer(file_path: path)
    assert {:ok, 0} = BufferProcess.set_option(pid, :auto_save_delay_ms, 0)

    Events.subscribe(:buffer_save_conflict, registry: @events)
    Events.subscribe(:buffer_saved, registry: @events)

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
      refute_buffer_saved(pid, path)
      assert File.read!(path) == "external"

      assert {:error, :file_changed} = BufferProcess.save(pid)
      assert File.read!(path) == "external"

      assert :ok = BufferProcess.force_save(pid)
      refute BufferProcess.save_conflict_blocked?(pid)
      assert File.read!(path) == "buffer more"
    after
      Events.unsubscribe(:buffer_saved, registry: @events)
      Events.unsubscribe(:buffer_save_conflict, registry: @events)
    end
  end

  defp start_buffer(opts) do
    opts = Keyword.merge([events_registry: @events, swap_dir: nil], opts)
    start_supervised!({BufferProcess, opts}, id: {:buffer, make_ref()})
  end

  defp park_mutation(buffer, path, operation, task) do
    target = {:buffer, path}
    {content, version} = BufferProcess.content_with_version(buffer)
    expected = FileMutation.revision(content, version, target)
    source = Minga.Buffer.EditSource.minga(task, "step-1")
    test = self()

    waiter =
      Task.async(fn ->
        caller = self()

        BufferProcess.conditional_mutate(buffer, expected, operation, target, source,
          on_wait: fn waiting_on -> send(test, {:parked, caller, waiting_on}) end
        )
      end)

    assert_receive {:parked, caller, ^buffer} when caller == waiter.pid
    waiter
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

  defp refute_buffer_saved(buffer, path) do
    assert %{auto_save_timer: nil} = Call.state(buffer)
    refute_received {:minga_event, :buffer_saved, %Events.BufferEvent{path: ^path}}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
