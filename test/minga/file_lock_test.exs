defmodule Minga.FileLockTest do
  use ExUnit.Case, async: true

  alias Minga.FileLock

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-file-lock-#{suffix}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  test "serializes concurrent callers across processes and keeps the lock file", %{dir: dir} do
    target = Path.join(dir, "settings.exs")
    parent = self()

    first =
      Task.async(fn ->
        FileLock.with_lock(target, fn ->
          send(parent, {:entered, :first, self()})

          receive do
            :release_first -> :first_done
          end
        end)
      end)

    assert_receive {:entered, :first, _pid}

    second =
      Task.async(fn ->
        FileLock.with_lock(target, fn ->
          send(parent, {:entered, :second})
          :second_done
        end)
      end)

    refute_receive {:entered, :second}, 100

    send(first.pid, :release_first)
    assert :first_done = Task.await(first)
    assert_receive {:entered, :second}
    assert :second_done = Task.await(second)
    assert File.exists?(target <> ".lock")
  end

  test "recovers immediately after a holder is killed with :kill", %{dir: dir} do
    target = Path.join(dir, "credentials.json")
    parent = self()

    {holder, monitor} =
      spawn_monitor(fn ->
        FileLock.with_lock(target, fn ->
          send(parent, :holding)

          receive do
            :never -> :ok
          end
        end)
      end)

    assert_receive :holding
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}

    assert :recovered = FileLock.with_lock(target, fn -> :recovered end)
  end

  test "pre-existing .lock file on disk does not block acquisition", %{dir: dir} do
    target = Path.join(dir, "config.exs")
    File.write!(target <> ".lock", "stale")

    assert :ok = FileLock.with_lock(target, fn -> :ok end)
  end

  test "refuses a symlink lock path", %{dir: dir} do
    target = Path.join(dir, "target.json")
    real_lock = Path.join(dir, "real.lock")
    File.write!(real_lock, "")
    File.ln_s!(real_lock, target <> ".lock")

    assert {:error, {:file_lock_failed, "eloop"}} = FileLock.with_lock(target, fn -> :nope end)
  end
end
