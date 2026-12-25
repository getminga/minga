defmodule Minga.FileLockTest do
  use ExUnit.Case, async: false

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

    assert {:error, :eloop} = FileLock.with_lock(target, fn -> :nope end)
  end

  test "symlinked parent followed by .. serializes against the real destination", %{dir: dir} do
    real_dir = Path.join(dir, "real")
    nested = Path.join(real_dir, "nested")
    File.mkdir_p!(nested)
    real_target = Path.join(real_dir, "keys.json")
    link_dir = Path.join(dir, "link_nested")
    File.ln_s!(nested, link_dir)
    via_link = Path.join(link_dir, "../keys.json")

    parent = self()

    holder =
      Task.async(fn ->
        FileLock.with_lock(via_link, fn ->
          send(parent, :holding_via_link)

          receive do
            :release_link -> :ok
          end
        end)
      end)

    assert_receive :holding_via_link

    waiter =
      Task.async(fn ->
        FileLock.with_lock(real_target, fn ->
          send(parent, :entered_real)
          :done
        end)
      end)

    refute_receive :entered_real, 100
    send(holder.pid, :release_link)
    assert :ok = Task.await(holder)
    assert_receive :entered_real
    assert :done = Task.await(waiter)
  end
end
