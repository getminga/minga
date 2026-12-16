defmodule Minga.Extension.StderrTeeTest do
  # The tee swaps the VM-wide `:standard_error` registration, so these tests cannot run alongside others.
  use ExUnit.Case, async: false

  alias Minga.Extension.StderrTee

  test "overlapping runs from two processes leave the original :standard_error registered" do
    original = Process.whereis(:standard_error)
    test_pid = self()

    first =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, :first_running)

          receive do
            :finish_first -> :ok
          end
        end)
      end)

    assert_receive :first_running

    second =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")
        StderrTee.run(capture, fn -> send(test_pid, :second_running) end)
      end)

    # The second run waits for the first instead of stacking a tee on top of it.
    refute_receive :second_running, 100

    send(first.pid, :finish_first)
    assert Task.await(first) == :ok
    assert_receive :second_running
    Task.await(second)

    assert Process.whereis(:standard_error) == original
    assert Process.alive?(original)
  end

  test "an untrappably killed caller hands the waiting install the original :standard_error" do
    original = Process.whereis(:standard_error)
    owner = GenServer.whereis(StderrTee)
    test_pid = self()

    first =
      spawn(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, :first_running)

          receive do
            :never -> :ok
          end
        end)
      end)

    on_exit(fn -> Process.exit(first, :kill) end)
    assert_receive :first_running
    first_tee = Process.whereis(:standard_error)
    refute first_tee == original

    second =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(
            test_pid,
            {:second_running, Process.whereis(:standard_error),
             :sys.get_state(owner).active.original}
          )
        end)
      end)

    await_waiters(owner, 1)
    Process.exit(first, :kill)

    # The second session replaced the real device, not the killed caller's tee.
    assert_receive {:second_running, second_tee, ^original}
    refute second_tee in [original, first_tee]
    Task.await(second)

    assert Process.whereis(:standard_error) == original
    assert Process.alive?(original)
    refute Process.alive?(first_tee)
  end

  test "a nested run in the same process runs inside the outer session instead of waiting on itself" do
    original = Process.whereis(:standard_error)
    {:ok, outer} = StringIO.open("")
    {:ok, inner} = StringIO.open("")

    result =
      StderrTee.run(outer, fn ->
        StderrTee.run(inner, fn -> :inner_done end)
      end)

    assert result == :inner_done
    assert Process.whereis(:standard_error) == original
  end

  test "a tee that dies mid-session gives the original back before the next install starts" do
    original = Process.whereis(:standard_error)
    owner = GenServer.whereis(StderrTee)
    test_pid = self()

    first =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, :first_running)

          receive do
            :finish_first -> Process.whereis(:standard_error)
          end
        end)
      end)

    assert_receive :first_running
    first_tee = Process.whereis(:standard_error)
    refute first_tee == original

    second =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, {:second_running, :sys.get_state(owner).active.original})
        end)
      end)

    await_waiters(owner, 1)
    Process.exit(first_tee, :kill)
    await_state(owner, fn state -> state.active.tee == nil end)

    # The first caller keeps running untapped, and the name is the real device again.
    assert Process.whereis(:standard_error) == original
    refute_receive {:second_running, _original}, 50

    send(first.pid, :finish_first)
    assert Task.await(first) == original
    assert_receive {:second_running, ^original}
    Task.await(second)
    await_state(owner, fn state -> state.retiring == nil end)

    assert Process.whereis(:standard_error) == original
    assert :persistent_term.get({StderrTee, :session}, nil) == nil
  end

  test "a restarted owner restores the original once the killed owner's tee has exited" do
    original = Process.whereis(:standard_error)
    owner = GenServer.whereis(StderrTee)
    test_pid = self()

    caller =
      spawn(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, :running)

          receive do
            :never -> :ok
          end
        end)
      end)

    on_exit(fn -> Process.exit(caller, :kill) end)
    assert_receive :running
    tee = Process.whereis(:standard_error)
    refute tee == original

    tee_monitor = Process.monitor(tee)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^tee_monitor, :process, ^tee, _reason}

    replacement = await_restart(owner)
    await_state(replacement, fn state -> state.retiring == nil end)

    assert Process.whereis(:standard_error) == original
    assert :persistent_term.get({StderrTee, :session}, nil) == nil

    {:ok, capture} = StringIO.open("")
    assert StderrTee.run(capture, fn -> :ran end) == :ran
    assert Process.whereis(:standard_error) == original
  end

  # Each :sys.get_state/1 is a synchronous round trip through the owner, so these wait without sleeping.
  defp await_waiters(owner, count) do
    unless :queue.len(:sys.get_state(owner).waiting) == count, do: await_waiters(owner, count)
  end

  defp await_state(owner, done?) do
    unless done?.(:sys.get_state(owner)), do: await_state(owner, done?)
  end

  defp await_restart(old_owner) do
    case GenServer.whereis(StderrTee) do
      pid when is_pid(pid) and pid != old_owner -> pid
      _other -> await_restart(old_owner)
    end
  end
end
