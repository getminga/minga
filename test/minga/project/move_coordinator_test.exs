defmodule Minga.Project.MoveCoordinatorTest do
  use ExUnit.Case, async: true

  alias Minga.Core.FileIdentity
  alias Minga.Project.MoveCoordinator

  @moduletag :tmp_dir

  test "rollback_if_unadopted fails closed when MoveCoordinator is unavailable", %{tmp_dir: dir} do
    target = Path.join(dir, "unavail-target")
    File.mkdir_p!(target)
    {:ok, %File.Stat{} = stat} = File.lstat(target)
    identity = FileIdentity.from_stat(stat)
    test_pid = self()

    assert :retained ==
             MoveCoordinator.rollback_if_unadopted(
               target,
               make_ref(),
               identity,
               fn ->
                 send(test_pid, :rollback_ran)
                 :ok
               end,
               :missing_move_coordinator_server
             )

    refute_received :rollback_ran
    assert File.dir?(target)
  end

  test "timed-out lock waiter cancels cleanly and never wedges subsequent callers",
       %{tmp_dir: dir} do
    server = start_supervised!({MoveCoordinator, name: nil})
    canonical = Path.join(dir, "locked-target")
    test_pid = self()

    holder =
      Task.async(fn ->
        MoveCoordinator.with_lock(
          canonical,
          fn ->
            send(test_pid, {:holder_acquired, self()})

            receive do
              :release_holder -> :ok
            end
          end,
          server
        )
      end)

    assert_receive {:holder_acquired, holder_pid}

    # Waiter times out while still alive and stays alive afterwards.
    assert {:timeout, _call} =
             catch_exit(
               MoveCoordinator.with_lock(
                 canonical,
                 fn -> flunk("timed-out waiter should not run") end,
                 server,
                 50
               )
             )

    send(holder_pid, :release_holder)
    assert :ok = Task.await(holder)

    # Subsequent caller acquires the lock without being blocked behind the timed-out waiter.
    assert :ok = MoveCoordinator.with_lock(canonical, fn -> :ok end, server, 1_000)
  end

  test "cancel_lock when lock was just granted right at timeout still hands off to next waiter",
       %{tmp_dir: dir} do
    server = start_supervised!({MoveCoordinator, name: nil})
    canonical = Path.join(dir, "race-cancel-target")
    lock_ref = make_ref()

    assert :ok =
             GenServer.call(server, {:acquire_lock, canonical, lock_ref, self()})

    # Enqueue a second waiter and then cancel the first holder via the timeout cleanup cast.
    :erlang.trace(server, true, [:receive])

    second =
      try do
        task =
          Task.async(fn ->
            MoveCoordinator.with_lock(canonical, fn -> :acquired_second end, server, 1_000)
          end)

        task_pid = task.pid

        assert_receive {:trace, ^server, :receive,
                        {:"$gen_call", {^task_pid, _}, {:acquire_lock, ^canonical, _, ^task_pid}}}

        task
      after
        :erlang.trace(server, false, [:receive])
      end

    GenServer.cast(server, {:cancel_lock, canonical, lock_ref})
    assert :acquired_second == Task.await(second)
  end
end
