defmodule MingaAgent.Tools.JobOwnerProcessTest do
  # Spawns real shell process groups through the native runner, which must not run async.
  use ExUnit.Case, async: false

  alias Minga.Test.ProcessTreeSignal
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tools.JobOwner

  @moduletag :heavy
  @moduletag :tmp_dir

  @epoch 3

  setup do
    # The test process stands in for the Session and receives the owner's reports.
    %{owner: start_supervised!({JobOwner, session: self(), epoch: @epoch})}
  end

  test "a job reads the input it is sent until it is closed, and stopping it sends TERM to its whole group, then KILL",
       %{
         owner: owner,
         tmp_dir: dir
       } do
    signal = ProcessTreeSignal.open!(dir)

    # The child reports TERM: `wait` returns as soon as a trapped signal arrives, so its trap runs at once. The shell
    # then ignores TERM, as do the sleeps it starts, so only KILL ends them. The child's output goes to /dev/null
    # because the job's output reader dies with the job, and a shell reporting its TERM-killed `sleep` to a reader that
    # is gone would die of SIGPIPE before its trap ran.
    command = """
    #{ProcessTreeSignal.shell_open(signal)}
    (trap 'echo term >&9; exit 0' TERM; echo child-ready >&9; sleep 60 & wait) >/dev/null 2>&1 &
    trap '' TERM
    read line; echo "input:$line" >&9
    cat >/dev/null; echo input-closed >&9
    while :; do sleep 1; done
    """

    assert :ok = JobOwner.start_background(owner, record(command, dir))
    signal = ProcessTreeSignal.await_line(signal, "child-ready")

    assert :ok = JobOwner.send_input(owner, "job-1", "hello\n")
    signal = ProcessTreeSignal.await_line(signal, "input:hello")
    assert :ok = JobOwner.send_input(owner, "job-1", "rest\n", true)
    signal = ProcessTreeSignal.await_line(signal, "input-closed")

    assert :ok = JobOwner.cancel(owner, "job-1")
    assert_received {:job_settled, "job-1", @epoch, :cancelled, nil, _output}

    # TERM reached the child; the group still died although the shell ignores TERM, so KILL followed.
    signal = ProcessTreeSignal.await_line(signal, "term")
    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "a killed owner takes its running job's process group with it", %{
    owner: owner,
    tmp_dir: dir
  } do
    signal = ProcessTreeSignal.open!(dir)
    command = ProcessTreeSignal.shell_open(signal) <> "; echo ready >&9; exec sleep 60"

    assert :ok = JobOwner.start_background(owner, record(command, dir))
    signal = ProcessTreeSignal.await_line(signal, "ready")

    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}

    assert ProcessTreeSignal.await_closed(signal) == ""
  end

  test "a foreground job reads no input: its standard input is already at end-of-file", %{
    owner: owner,
    tmp_dir: dir
  } do
    record =
      Record.admit(
        "job-1",
        @epoch,
        %{command: "cat; echo after-eof", cwd: dir, background?: false, timeout_secs: 60},
        DateTime.utc_now()
      )

    assert {:settled, {:ok, output}, {:completed, 0}} = JobOwner.start_foreground(owner, record)
    assert output =~ "after-eof"
  end

  defp record(command, cwd) do
    spec = %{command: command, cwd: cwd, background?: true, timeout_secs: 60}
    Record.admit("job-1", @epoch, spec, DateTime.utc_now())
  end
end
