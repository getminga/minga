defmodule Minga.DebugLogTest do
  # Not async: DebugLog subscribes to the global Events registry and these tests assert on flat log files.
  use ExUnit.Case, async: false

  alias Minga.DebugLog
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.HandledObserver
  require Logger

  setup do
    ensure_events_registry()

    dir =
      Path.join(System.tmp_dir!(), "minga_debug_log_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, dir: dir}
  end

  test "start_link creates a file with a session header", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path)

    assert File.exists?(path)
    assert File.read!(path) =~ "Minga #{Minga.version()} | Elixir #{System.version()} | OTP"

    stop_debug_log(pid)
  end

  test "starting an existing named writer reuses the same path and rejects a different path", %{
    dir: dir
  } do
    path = Path.join(dir, "debug.log")
    other_path = Path.join(dir, "other.log")
    pid = start_named_debug_log(path)

    assert {:ok, ^pid} = DebugLog.start(path)
    assert {:error, {:debug_log_already_started, ^path, ^other_path}} = DebugLog.start(other_path)

    stop_debug_log(pid)
  end

  test "DebugLog.flush/0 writes buffered entries for the named writer", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_named_debug_log(path)
    text = unique_text("debug-log-named-flush")

    Events.broadcast(:log_message, %LogMessageEvent{text: text, level: :info})
    assert :ok = DebugLog.flush()

    assert File.read!(path) =~ text

    stop_debug_log(pid)
  end

  test "DebugLog.flush/0 reports when a configured path has no running writer", %{dir: dir} do
    path = Path.join(dir, "debug-log-missing.log")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :debug_log_path, path)

    assert {:error, {:debug_log_not_running, ^path}} = DebugLog.flush()
  after
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :debug_log_path)
  end

  test "DebugLog.stop/0 reports when a configured path has no running writer", %{dir: dir} do
    path = Path.join(dir, "debug-log-stop-missing.log")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :debug_log_path, path)

    assert {:error, {:debug_log_not_running, ^path}} = DebugLog.stop()
  after
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :debug_log_path)
  end

  test "DebugLog.flush/1 writes buffered entries to disk", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path)
    text = unique_text("debug-log-info")

    Events.broadcast(:log_message, %LogMessageEvent{text: text, level: :info})
    assert :ok = DebugLog.flush(pid)

    assert File.read!(path) =~ text

    stop_debug_log(pid)
  end

  test "DebugLog.stop/0 flushes buffered entries and is benign when already stopped", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    _pid = start_named_debug_log(path, flush_after: 60_000)
    text = unique_text("debug-log-stop-flush")

    Events.broadcast(:log_message, %LogMessageEvent{text: text, level: :info})

    assert :ok = DebugLog.stop()
    assert File.read!(path) =~ text
    assert Process.whereis(Minga.DebugLog) == nil
    assert :ok = DebugLog.stop()
  end

  test "warning events are prefixed", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path)
    text = unique_text("debug-log-warning")
    second = unique_text("debug-log-warning-second")

    Events.broadcast(:log_message, %LogMessageEvent{text: "#{text}\n#{second}", level: :warning})
    flush(pid)

    content = File.read!(path)
    assert content =~ "[WARNING] #{text}"
    assert content =~ "[WARNING] #{second}"

    stop_debug_log(pid)
  end

  test "error events preserve error severity", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path)
    text = unique_text("debug-log-error")

    Events.broadcast(:log_message, %LogMessageEvent{text: text, level: :error})
    flush(pid)

    assert File.read!(path) =~ "[ERROR] #{text}"

    stop_debug_log(pid)
  end

  test "logger error events preserve error severity", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path)
    text = unique_text("debug-log-logger-error")

    Logger.error(text)
    Logger.flush()
    flush(pid)

    content = File.read!(path)
    assert content =~ "[ERROR]"
    assert content =~ text

    stop_debug_log(pid)
  end

  test "unwritable path returns an error", %{dir: dir} do
    path = Path.join([dir, "missing", "debug.log"])
    trap_exit? = Process.flag(:trap_exit, true)

    try do
      assert {:error, {:debug_log_unwritable, ^path, :enoent}} =
               DebugLog.start_link(path: path, name: nil)
    after
      Process.flag(:trap_exit, trap_exit?)
    end
  end

  test "existing files are appended, not truncated", %{dir: dir} do
    path = Path.join(dir, "debug.log")
    File.write!(path, "existing debug context\n")

    pid = start_debug_log(path)
    content = File.read!(path)

    assert content =~ "existing debug context"
    assert content =~ "--- Minga debug log session ---"

    stop_debug_log(pid)
  end

  test "short flush_after writes buffered entries on the real debounce timer", %{dir: dir} do
    registry = unique_registry_name()
    start_supervised!({Registry, keys: :duplicate, name: registry})
    path = Path.join(dir, "debug.log")
    pid = start_debug_log(path, flush_after: 5, registry: registry)
    HandledObserver.observe(pid)
    text = unique_text("debug-log-timer-flush")

    Events.broadcast(:log_message, %LogMessageEvent{text: text, level: :info}, registry)

    assert_receive {:handled, ^pid, {:flush, _token}, %DebugLog{buffer: []}}
    assert File.read!(path) =~ text

    stop_debug_log(pid)
  end

  test "re-subscribes when the events registry restarts", %{dir: dir} do
    registry = unique_registry_name()
    path = Path.join(dir, "debug-retry.log")
    trap_exit? = Process.flag(:trap_exit, true)

    try do
      {:ok, registry_pid} = Registry.start_link(keys: :duplicate, name: registry)

      {:ok, pid} =
        DebugLog.start_link(path: path, name: nil, registry: registry, registry_retry_after: 5)

      first = unique_text("debug-log-registry-before-restart")
      Events.broadcast(:log_message, %LogMessageEvent{text: first, level: :info}, registry)
      flush(pid)
      assert File.read!(path) =~ first

      HandledObserver.observe(pid)

      # Registry partitions are named; once they are down the registry can start again.
      partition_monitors =
        for {_id, child, _type, _modules} <- Supervisor.which_children(registry_pid),
            do: Process.monitor(child)

      Process.exit(registry_pid, :kill)
      assert_receive {:EXIT, ^registry_pid, :killed}
      for ref <- partition_monitors, do: assert_receive({:DOWN, ^ref, :process, _pid, _reason})

      assert_receive {:handled, ^pid, {:DOWN, _ref, :process, ^registry_pid, _reason}, _state}

      assert File.read!(path) =~ "[debug-log] events registry down"

      assert_receive {:handled, ^pid, {:retry_registry_subscription, _token},
                      %DebugLog{registry_retry_reported: true}}

      assert File.read!(path) =~ "[debug-log] events registry retry failed"

      {:ok, replacement_pid} = Registry.start_link(keys: :duplicate, name: registry)

      assert_receive {:handled, ^pid, {:retry_registry_subscription, _token},
                      %DebugLog{registry_pid: ^replacement_pid}}

      assert pid in Events.subscribers(:log_message, registry)
      assert File.read!(path) =~ "[debug-log] events registry re-subscribed"

      second = unique_text("debug-log-registry-after-restart")
      Events.broadcast(:log_message, %LogMessageEvent{text: second, level: :info}, registry)
      flush(pid)
      assert File.read!(path) =~ second

      stop_debug_log(pid)
    after
      Process.flag(:trap_exit, trap_exit?)
    end
  end

  defp ensure_events_registry do
    if Process.whereis(Minga.EventBus) == nil do
      start_supervised!(Minga.Events.child_spec(name: Minga.EventBus))
    end

    :ok
  end

  defp start_debug_log(path, opts \\ []) do
    {:ok, pid} = DebugLog.start_link(Keyword.merge([path: path, name: nil], opts))
    pid
  end

  defp start_named_debug_log(path, opts \\ []) do
    {:ok, pid} = DebugLog.start(Keyword.merge([path: path], opts))
    pid
  end

  defp stop_debug_log(pid) do
    assert :ok = DebugLog.stop(pid)
  end

  defp flush(pid) do
    assert :ok = DebugLog.flush(pid)
  end

  defp unique_registry_name do
    String.to_atom("debug_log_registry_#{System.unique_integer([:positive])}")
  end

  defp unique_text(prefix) do
    "#{prefix}-#{System.unique_integer([:positive])}"
  end
end
