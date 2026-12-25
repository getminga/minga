defmodule Minga.PrivateStoreTest do
  use ExUnit.Case, async: false

  alias Minga.FileLock
  alias Minga.PrivateStore

  setup do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-private-store-#{suffix}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  test "reads missing, writes private 0o600 bytes, and supports noop abort", %{dir: dir} do
    target = Path.join(dir, "secret.json")

    assert :ok =
             PrivateStore.update(target, :block, fn :missing ->
               {:write, ~s({"a":1})}
             end)

    assert File.read!(target) == ~s({"a":1})
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600

    assert {:ok, :unchanged} =
             PrivateStore.update(target, :block, fn ~s({"a":1}) ->
               {:noop, :unchanged}
             end)

    assert File.read!(target) == ~s({"a":1})
  end

  test "nonblock returns :ebusy while FileLock holds the same lock file", %{dir: dir} do
    target = Path.join(dir, "oauth.json")
    parent = self()

    holder =
      Task.async(fn ->
        FileLock.with_lock(target, fn ->
          send(parent, :lock_held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :lock_held
    assert {:error, :ebusy} = PrivateStore.update(target, :nonblock, fn _ -> {:write, "x"} end)
    send(holder.pid, :release)
    assert :ok = Task.await(holder)
  end

  test "refuses group-writable parent directory with :unsafe_staging", %{dir: dir} do
    shared = Path.join(dir, "shared")
    File.mkdir_p!(shared)
    File.chmod!(shared, 0o775)
    target = Path.join(shared, "secret.json")

    assert {:error, :unsafe_staging} =
             PrivateStore.update(target, :block, fn :missing -> {:write, "secret"} end)

    refute File.exists?(target)
  end

  test "raising callback aborts and reaps helper so the next update does not see :ebusy", %{
    dir: dir
  } do
    target = Path.join(dir, "recover.json")

    assert_raise RuntimeError, "callback boom", fn ->
      PrivateStore.update(target, :block, fn :missing -> raise "callback boom" end)
    end

    assert :ok =
             PrivateStore.update(target, :nonblock, fn :missing ->
               {:write, ~s({"recovered":true})}
             end)

    assert File.read!(target) == ~s({"recovered":true})
  end
end
