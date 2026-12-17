defmodule MingaAgent.Session.ChildrenTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.ChildLedger
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Session.Children

  @now ~U[2026-12-06 12:00:00Z]

  # The test process stands in for each runner, so the casts a runner would get arrive in its mailbox.
  defp running_child(task) do
    children = Children.new(:no_runner_supervisor, :no_session_manager)

    {:ok, _records, ledger} =
      ChildLedger.admit(children.ledger, [%{agent: :task, task: task, context: ""}], @now)

    ledger = ChildLedger.bind_runner(ledger, "agent-1", self())
    {_started, ledger} = ChildLedger.start_ready(ledger)
    ledger = ChildLedger.attach(ledger, "agent-1", self(), "session-1", "model")
    %{children | ledger: ledger, capabilities: %{self() => {make_ref(), make_ref()}}}
  end

  test "a message for a working child steers its current request" do
    children = running_child("work")
    {_owner, current_run} = Map.fetch!(children.capabilities, self())
    assert {:ok, _children} = Children.message(children, "agent-1", "also check x", @now)
    assert_received {:"$gen_cast", {^current_run, {:steer, "also check x"}}}
  end

  test "a message that reached the runner after its request settled becomes a counted follow-up" do
    children = running_child("work")
    runner = self()

    {:settled, _record, children} =
      Children.event(children, "agent-1", runner, {:settled, :completed, "first answer", 1}, @now)

    {:ok, children} =
      Children.event(children, "agent-1", runner, {:steer_missed, "also check x"}, @now)

    {owner, current_run} = Map.fetch!(children.capabilities, runner)
    assert_received {:"$gen_cast", {:follow_up, ^owner, ^current_run, "also check x", rep_seq}}
    assert rep_seq > 1

    assert {:ok, %Record{status: :running, run_seq: ^rep_seq}} =
             Children.fetch(children, "agent-1")

    assert ChildLedger.running_count(children.ledger) == 1

    # Stale settled event from run 1 cannot settle run 2.
    assert :stale =
             Children.event(
               children,
               "agent-1",
               runner,
               {:settled, :completed, "stale run 1", 1},
               @now
             )

    {:settled, _record, children} =
      Children.event(
        children,
        "agent-1",
        runner,
        {:settled, :completed, "second answer", rep_seq},
        @now
      )

    assert {:ok, %Record{status: {:ended, :completed}, output: "second answer", notice: :pending}} =
             Children.fetch(children, "agent-1")
  end

  test "a message a still-running child refused is dropped, not sent back to its runner" do
    assert :stale =
             Children.event(running_child("work"), "agent-1", self(), {:steer_missed, "x"}, @now)

    refute_received {:"$gen_cast", _request}
  end

  test "admission past the retained limit evicts an ended, delivered child and ends its session" do
    runners = start_supervised!(DynamicSupervisor)
    children = %{running_child("old") | supervisor: runners}
    {owner, _run} = Map.fetch!(children.capabilities, self())

    {:settled, _record, children} =
      Children.event(children, "agent-1", self(), {:settled, :completed, "done", 1}, @now)

    children = Children.mark_delivered(children, ["agent-1"])

    # Fill every other slot with children whose results are still owed, so only the old child can make room.
    filler =
      for n <- 2..ChildLedger.max_retained(), do: %{agent: :task, task: "owed #{n}", context: ""}

    {:ok, _records, ledger} = ChildLedger.admit(children.ledger, filler, @now)
    children = %{children | ledger: %{ledger | records: Map.new(ledger.records, &owe_result/1)}}

    assert {:ok, [%Record{id: "agent-129"}], children} =
             Children.spawn(children, "", [%{agent: :scout, task: "new"}], @now)

    assert_received {:"$gen_cast", {:shut_down, ^owner}}
    assert {:error, :child_not_found} = Children.fetch(children, "agent-1")
  end

  defp owe_result({id, {seq, %Record{status: :queued} = record}}),
    do: {id, {seq, %{record | status: {:ended, :failed}, notice: :pending}}}

  defp owe_result(entry), do: entry

  test "await from an exited caller does not consume pending notices" do
    {:settled, _record, children} =
      Children.event(
        running_child("work"),
        "agent-1",
        self(),
        {:settled, :completed, "done", 1},
        @now
      )

    {dead_pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead_pid, :normal}

    assert {:reply, {:ok, %{records: [], timed_out?: false}}, unchanged} =
             Children.await(children, {dead_pid, make_ref()}, ["agent-1"], 1_000)

    assert [%Record{id: "agent-1", notice: :pending}] =
             ChildLedger.pending_notices(unchanged.ledger)
  end

  test "await preserves pending notices until explicit notice delivery" do
    {:settled, _record, children} =
      Children.event(
        running_child("work"),
        "agent-1",
        self(),
        {:settled, :completed, "done", 1},
        @now
      )

    assert {:reply, {:ok, %{records: [%Record{id: "agent-1"}], timed_out?: false}}, still_pending} =
             Children.await(children, {self(), make_ref()}, ["agent-1"], 1_000)

    assert [%Record{id: "agent-1", notice: :pending}] =
             ChildLedger.pending_notices(still_pending.ledger)

    delivered = Children.mark_delivered(still_pending, ["agent-1"])
    assert [] == ChildLedger.pending_notices(delivered.ledger)
  end

  test "stopping a queued follow-up shuts down its open runner and clears runner" do
    children = running_child("first")
    {owner, _run} = Map.fetch!(children.capabilities, self())

    # Fill remaining running slots plus one queued waiter so agent-33 takes slot 32 when agent-1 settles.
    extra =
      for n <- 2..(ChildLedger.max_running() + 1),
          do: %{agent: :task, task: "slot #{n}", context: ""}

    {:ok, extra_records, ledger} = ChildLedger.admit(children.ledger, extra, @now)

    ledger =
      Enum.reduce(extra_records, ledger, fn record, acc ->
        ChildLedger.bind_runner(acc, record.id, spawn(fn -> :ok end))
      end)

    {_started, ledger} = ChildLedger.start_ready(ledger)
    children = %{children | ledger: ledger}

    {:settled, _record, children} =
      Children.event(children, "agent-1", self(), {:settled, :completed, "first", 1}, @now)

    assert {:ok, queued} = Children.message(children, "agent-1", "follow-up", @now)
    assert {:ok, %Record{status: :queued, runner: pid}} = Children.fetch(queued, "agent-1")
    assert pid == self()

    assert {:ok, stopped} = Children.stop(queued, "agent-1", @now)
    assert_received {:"$gen_cast", {:shut_down, ^owner}}

    assert {:ok, %Record{status: {:ended, :cancelled}, runner: nil}} =
             Children.fetch(stopped, "agent-1")

    assert [%Record{id: "agent-1", notice: :pending}] =
             ChildLedger.pending_notices(stopped.ledger)
  end
end
