defmodule MingaAgent.Session.ChildLedgerTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.ChildLedger
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Session.JobNotice

  @now ~U[2026-12-06 12:00:00Z]

  defp specs(count),
    do: for(n <- 1..count, do: %{agent: :task, task: "task #{n}", context: "ctx"})

  defp runner, do: spawn(fn -> :ok end)

  defp bind_runners(ledger, ids) do
    Enum.reduce(ids, ledger, fn id, acc -> ChildLedger.bind_runner(acc, id, runner()) end)
  end

  test "at most 32 children run at once; the rest wait for a slot in admission order" do
    {:ok, records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(34), @now)
    assert Enum.all?(records, &(&1.status == :queued))

    ledger = bind_runners(ledger, Enum.map(records, & &1.id))
    {_started, ledger} = ChildLedger.start_ready(ledger)
    assert ChildLedger.running_count(ledger) == 32
    assert {:ok, %Record{status: :queued}} = ChildLedger.fetch(ledger, "agent-33")

    {:ok, %Record{runner: pid, run_seq: run_seq}} = ChildLedger.fetch(ledger, "agent-1")

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", pid, run_seq, :completed, "done", @now)

    {[{%Record{id: "agent-33"}, nil}], ledger} = ChildLedger.start_ready(ledger)
    assert {:ok, %Record{status: :queued}} = ChildLedger.fetch(ledger, "agent-34")
  end

  test "a settle from another runner is ignored, and one end takes effect per request" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(1), @now)
    pid = runner()
    ledger = ChildLedger.bind_runner(ledger, "agent-1", pid)
    {_started, ledger} = ChildLedger.start_ready(ledger)

    assert :stale = ChildLedger.settle(ledger, "agent-1", runner(), 1, :completed, "forged", @now)
    assert {:ok, %Record{status: :running}} = ChildLedger.fetch(ledger, "agent-1")

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", pid, 1, :cancelled, "partial", @now)

    assert :stale = ChildLedger.settle(ledger, "agent-1", pid, 1, :completed, "late", @now)

    assert {:ok, %Record{status: {:ended, :cancelled}, output: "partial", notice: :pending}} =
             ChildLedger.fetch(ledger, "agent-1")
  end

  test "an ended child with a session takes a follow-up; one whose runner is gone does not" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(2), @now)
    [first, second] = [runner(), runner()]

    ledger =
      ledger
      |> ChildLedger.bind_runner("agent-1", first)
      |> ChildLedger.bind_runner("agent-2", second)

    {_started, ledger} = ChildLedger.start_ready(ledger)

    assert {:error, :child_busy} = ChildLedger.follow_up(ledger, "agent-1", "more")

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", first, 1, :cancelled, "stopped", @now)

    assert {:ok, followed} = ChildLedger.follow_up(ledger, "agent-1", "more")

    assert {[{%Record{id: "agent-1", runner: ^first}, "more"}], _} =
             ChildLedger.start_ready(followed)

    ledger = ChildLedger.runner_down(ledger, second, :killed, @now)

    assert {:ok,
            %Record{
              status: {:ended, :failed},
              runner: nil,
              output: "The child agent stopped" <> _
            }} =
             ChildLedger.fetch(ledger, "agent-2")

    assert {:error, :child_session_gone} = ChildLedger.follow_up(ledger, "agent-2", "more")
  end

  test "follow_up preserves pending notices and queues at the FIFO tail, while pending_notices ignores non-settled records" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(2), @now)
    [first, second] = [runner(), runner()]

    ledger =
      ledger
      |> ChildLedger.bind_runner("agent-1", first)
      |> ChildLedger.bind_runner("agent-2", second)

    {_started, ledger} = ChildLedger.start_ready(ledger)

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", first, 1, :completed, "done", @now)

    assert [%Record{id: "agent-1", notice: :pending, pending_notice_count: 1}] =
             ChildLedger.pending_notices(ledger)

    assert {:ok, followed} = ChildLedger.follow_up(ledger, "agent-1", "more")

    assert {:ok, %Record{status: :queued, notice: :pending, pending_notice_count: 1}} =
             ChildLedger.fetch(followed, "agent-1")

    assert [%Record{id: "agent-1", status: :queued, notice: :pending}] =
             ChildLedger.pending_notices(followed)

    # Even if a never-settled record carries notice: :pending, pending_notices excludes it.
    {seq, non_ended} = Map.fetch!(followed.records, "agent-2")

    tainted = %{
      followed
      | records: Map.put(followed.records, "agent-2", {seq, %{non_ended | notice: :pending}})
    }

    assert [%Record{id: "agent-1"}] = ChildLedger.pending_notices(tainted)
  end

  test "a queued child can be cancelled before it starts" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(1), @now)
    assert {:ok, ledger} = ChildLedger.cancel_queued(ledger, "agent-1", @now)

    assert [%Record{id: "agent-1", status: {:ended, :cancelled}}] =
             ChildLedger.pending_notices(ledger)

    assert {:error, :not_queued} = ChildLedger.cancel_queued(ledger, "agent-1", @now)
  end

  test "admission evicts only ended, delivered children without a session" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(128), @now)
    assert {:error, {:child_limit, :retained, 128}} = ChildLedger.admit(ledger, specs(1), @now)

    {:ok, ledger} = ChildLedger.cancel_queued(ledger, "agent-1", @now)
    assert {:error, {:child_limit, :retained, 128}} = ChildLedger.admit(ledger, specs(1), @now)

    ledger = ChildLedger.mark_notices_delivered(ledger, ["agent-1"])
    assert {:ok, [%Record{id: "agent-129"}], ledger} = ChildLedger.admit(ledger, specs(1), @now)
    assert {:error, :child_not_found} = ChildLedger.fetch(ledger, "agent-1")
  end

  test "a notice carries the final answer, cut to 5,000 lines with a pointer to the rest" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(1), @now)
    pid = runner()
    ledger = ChildLedger.bind_runner(ledger, "agent-1", pid)
    {_started, ledger} = ChildLedger.start_ready(ledger)
    answer = Enum.map_join(1..6_000, "\n", &"line #{&1}")

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", pid, 1, :completed, answer, @now)

    [record] = ChildLedger.pending_notices(ledger)
    %{content: [%{text: text}], metadata: %{job_ids: ["agent-1"]}} = JobNotice.message([record])
    assert :ok = JobNotice.validate(JobNotice.message([record]))
    assert text =~ "Agent agent-1 (task: task 1) finished. Its final answer:\nline 1\n"
    assert text =~ "line 5000\n[Answer truncated"
    refute text =~ "line 5001"
    assert text =~ ~s|task_inspect("agent-1")|
  end

  test "a notice cuts an answer over 500,000 bytes" do
    record = %Record{
      id: "agent-7",
      agent: :scout,
      task: "look",
      context: "",
      started_at: @now,
      status: {:ended, :completed},
      output: String.duplicate("é", 300_000)
    }

    answer = JobNotice.child_answer(record)
    assert byte_size(answer) < 500_200
    assert String.valid?(answer)
    assert answer =~ "[Answer truncated"
  end

  test "bind_runner rejects non-queued records, bound records, and duplicate runner pids" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(2), @now)
    first = runner()
    second = runner()

    bound = ChildLedger.bind_runner(ledger, "agent-1", first)
    assert ChildLedger.bind_runner(bound, "agent-1", second) == bound
    assert ChildLedger.bind_runner(bound, "agent-2", first) == bound

    {_started, running} = ChildLedger.start_ready(bound)
    assert ChildLedger.bind_runner(running, "agent-1", second) == running

    {:ok, _settled, ended} =
      ChildLedger.settle(running, "agent-1", first, 1, :completed, "done", @now)

    assert ChildLedger.bind_runner(ended, "agent-1", second) == ended
  end

  test "start_ready skips nothing past an unbound queued child and fail_start only settles unbound queued records" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(2), @now)
    second = runner()
    unbound_head = ChildLedger.bind_runner(ledger, "agent-2", second)

    assert {[], ^unbound_head} = ChildLedger.start_ready(unbound_head)
    assert ChildLedger.fail_start(unbound_head, "agent-2", "nope", @now) == unbound_head

    failed = ChildLedger.fail_start(unbound_head, "agent-1", "spawn failed", @now)
    assert {:ok, %Record{status: {:ended, :failed}}} = ChildLedger.fetch(failed, "agent-1")
    assert ChildLedger.fail_start(failed, "agent-1", "twice", @now) == failed

    assert {[{%Record{id: "agent-2"}, nil}], started} = ChildLedger.start_ready(failed)
    assert ChildLedger.fail_start(started, "agent-2", "late", @now) == started
  end

  test "follow_up allocates fresh FIFO sequence after queued peers and cancel_queued clears runner without dropping prior notices" do
    {:ok, records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(33), @now)
    first_32 = records |> Enum.take(32) |> Enum.map(& &1.id)
    ledger = bind_runners(ledger, Enum.map(records, & &1.id))
    {_started, ledger} = ChildLedger.start_ready(ledger)

    {:ok, %Record{runner: pid1, run_seq: run1_seq}} = ChildLedger.fetch(ledger, "agent-1")

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", pid1, run1_seq, :completed, "done", @now)

    {:ok, ledger} = ChildLedger.follow_up(ledger, "agent-1", "again")

    # Starting the ready slot picks agent-33 (admitted before agent-1's follow_up) and keeps agent-1 queued.
    {[{%Record{id: "agent-33"}, nil}], ledger} = ChildLedger.start_ready(ledger)
    assert hd(first_32) == "agent-1"

    {:ok, cancelled} = ChildLedger.cancel_queued(ledger, "agent-1", @now)

    assert {:ok, %Record{status: {:ended, :cancelled}, runner: nil, pending_notice_count: 2}} =
             ChildLedger.fetch(cancelled, "agent-1")

    once = ChildLedger.mark_notices_delivered(cancelled, ["agent-1"])

    assert {:ok, %Record{pending_notice_count: 1, notice: :pending}} =
             ChildLedger.fetch(once, "agent-1")

    twice = ChildLedger.mark_notices_delivered(once, ["agent-1"])

    assert {:ok, %Record{pending_notice_count: 0, notice: :delivered}} =
             ChildLedger.fetch(twice, "agent-1")
  end

  test "settle fences stale run sequences after follow_up re-queues the same runner pid" do
    {:ok, _records, ledger} = ChildLedger.admit(ChildLedger.new(), specs(1), @now)
    pid = runner()
    ledger = ChildLedger.bind_runner(ledger, "agent-1", pid)
    {[{%Record{run_seq: seq1}, nil}], ledger} = ChildLedger.start_ready(ledger)
    assert seq1 == 1

    {:ok, _settled, ledger} =
      ChildLedger.settle(ledger, "agent-1", pid, seq1, :completed, "run 1", @now)

    {:ok, ledger} = ChildLedger.follow_up(ledger, "agent-1", "run 2 prompt")
    {[{%Record{run_seq: seq2}, "run 2 prompt"}], ledger} = ChildLedger.start_ready(ledger)
    assert seq2 > seq1

    # A stale report carrying seq1 from the same runner pid cannot resolve run 2.
    assert :stale =
             ChildLedger.settle(ledger, "agent-1", pid, seq1, :completed, "stale run 1", @now)

    assert {:ok, %Record{status: :running, output: "run 1"}} =
             ChildLedger.fetch(ledger, "agent-1")

    {:ok, _record, settled} =
      ChildLedger.settle(ledger, "agent-1", pid, seq2, :completed, "run 2", @now)

    assert {:ok,
            %Record{
              status: {:ended, :completed},
              output: "run 2",
              pending_notice_count: 2
            }} = ChildLedger.fetch(settled, "agent-1")
  end
end
