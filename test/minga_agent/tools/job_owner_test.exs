defmodule MingaAgent.Tools.JobOwnerTest do
  # Spawns shell OS processes via Shell.execute, which must not run async.
  use ExUnit.Case, async: false

  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tools.JobOwner
  alias Minga.Test.HandledObserver

  # Real OS commands with wall-clock timeouts make these inherently slow.
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  @epoch 3
  @collector_debounce_ms 200

  defmodule CrashBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell(_command, _cwd, _timeout_secs, _opts), do: exit(:backend_crashed)
  end

  setup do
    # The test process stands in for the Session and receives the owner's reports.
    owner = start_supervised!({JobOwner, session: self(), epoch: @epoch})
    %{owner: owner}
  end

  describe "start_foreground/3" do
    test "runs the job, returns the shell result, and reports start and end", %{owner: owner} do
      record = record("job-1", "echo hello")

      assert {:settled, {:ok, output}, {:completed, 0}} = JobOwner.start_foreground(owner, record)
      assert output =~ "hello"

      assert_received {:job_started, "job-1", @epoch}
      assert_received {:job_settled, "job-1", @epoch, :completed, 0, %{preview: preview}}
      assert preview =~ "hello"
    end

    test "a nonzero exit settles as failed with the observed exit code", %{owner: owner} do
      record = record("job-1", "echo PASS; exit 42")

      assert {:settled, {:ok, output}, {:failed, 42}} = JobOwner.start_foreground(owner, record)
      assert output =~ "PASS"
      assert_received {:job_settled, "job-1", @epoch, :failed, 42, _output}
    end

    test "a timeout settles as timeout without an exit code", %{owner: owner} do
      timeout_secs = 15
      record = record("job-1", "printf 'started'; sleep 30", timeout_secs: timeout_secs)
      offset = :atomics.new(1, signed: false)

      opts = [
        monotonic_ms: fn ->
          System.monotonic_time(:millisecond) + @collector_debounce_ms + :atomics.get(offset, 1)
        end,
        on_output: fn
          "started" -> :atomics.put(offset, 1, timeout_secs * 1_000)
          _chunk -> :ok
        end
      ]

      assert {:settled, {:error, {:incomplete, :timeout, "started"}}, {:timeout, nil}} =
               JobOwner.start_foreground(owner, record, opts)

      assert_received {:job_settled, "job-1", @epoch, :timeout, nil, _output}
    end

    test "a crashed job task settles as crashed and errors the caller", %{owner: owner} do
      record = record("job-1", "ignored")

      assert {:settled, {:error, message}, {:crashed, nil}} =
               JobOwner.start_foreground(owner, record, process_backend: CrashBackend)

      assert message =~ "backend_crashed"
      assert_received {:job_settled, "job-1", @epoch, :crashed, nil, _output}
    end
  end

  describe "start_background/3" do
    test "returns once the task runs and reports its end later", %{owner: owner} do
      assert :ok =
               JobOwner.start_background(owner, record("job-1", "echo hello", background?: true))

      assert_received {:job_started, "job-1", @epoch}
      assert_receive {:job_settled, "job-1", @epoch, :completed, 0, _output}, 5_000
    end

    test "a nonzero exit fails the job and reports the real exit code", %{owner: owner} do
      record = record("job-1", "echo PASS; exit 42", background?: true)
      assert :ok = JobOwner.start_background(owner, record)

      assert_receive {:job_settled, "job-1", @epoch, :failed, 42, %{preview: preview}}, 5_000
      assert preview =~ "PASS"
    end
  end

  describe "start checks" do
    test "refuses a record admitted under another epoch", %{owner: owner} do
      stale = record("job-1", "echo never", epoch: @epoch - 1)

      assert {:error, :stale_epoch} = JobOwner.start_foreground(owner, stale)
      refute_received {:job_started, _id, _epoch}
    end

    test "refuses to run the same job id twice", %{owner: owner} do
      record = record("job-1", "sleep 60", background?: true, timeout_secs: 60)

      assert :ok = JobOwner.start_background(owner, record)
      assert {:error, :already_running} = JobOwner.start_background(owner, record)
    end
  end

  describe "cancel/2" do
    test "kills a running job and reports it cancelled", %{owner: owner} do
      record = record("job-1", "sleep 60", background?: true, timeout_secs: 60)
      assert :ok = JobOwner.start_background(owner, record)

      assert :ok = JobOwner.cancel(owner, "job-1")
      assert_received {:job_settled, "job-1", @epoch, :cancelled, nil, _output}
    end

    test "errors a waiting foreground caller when its job is cancelled", %{owner: owner} do
      record = record("job-1", "sleep 60", timeout_secs: 60)
      caller = Task.async(fn -> JobOwner.start_foreground(owner, record) end)
      assert_receive {:job_started, "job-1", @epoch}, 5_000

      assert :ok = JobOwner.cancel(owner, "job-1")
      assert {:settled, {:error, "job cancelled"}, {:cancelled, nil}} = Task.await(caller)
    end

    test "returns not found for an ended or unknown job", %{owner: owner} do
      assert :ok =
               JobOwner.start_background(owner, record("job-1", "echo fast", background?: true))

      assert_receive {:job_settled, "job-1", @epoch, _outcome, _code, _output}, 5_000

      assert {:error, :job_not_found} = JobOwner.cancel(owner, "job-1")
      assert {:error, :job_not_found} = JobOwner.cancel(owner, "nonexistent")
    end

    test "a start that arrives after its cancel is refused and never runs", %{owner: owner} do
      assert {:error, :job_not_found} = JobOwner.cancel(owner, "job-1")

      assert {:error, :cancelled} =
               JobOwner.start_background(owner, record("job-1", "echo late", background?: true))

      refute_received {:job_started, "job-1", @epoch}
    end
  end

  describe "auto-background" do
    test "a foreground job still running at the threshold returns its id and keeps running", %{
      owner: owner
    } do
      dir = Minga.Test.TempDir.create!()

      record =
        record("job-1", "echo started; while [ ! -f release ]; do sleep 0.05; done; echo done",
          cwd: dir,
          timeout_secs: 30
        )

      assert {:backgrounded, "job-1"} =
               JobOwner.start_foreground(owner, record, auto_background_ms: 300)

      assert_receive {:job_backgrounded, "job-1", @epoch}
      assert await_output(owner, "job-1", "started") =~ "started"

      File.write!(Path.join(dir, "release"), "")
      assert_receive {:job_settled, "job-1", @epoch, :completed, 0, %{preview: preview}}, 10_000
      assert preview =~ "done"
    end

    test "a job that ends before the threshold is never moved", %{owner: owner} do
      record = record("job-1", "echo quick")

      assert {:settled, {:ok, _output}, {:completed, 0}} =
               JobOwner.start_foreground(owner, record, auto_background_ms: 5_000)

      refute_received {:job_backgrounded, "job-1", @epoch}
    end
  end

  describe "live output and input" do
    test "a running job's output can be read while it runs", %{owner: owner} do
      assert :ok =
               JobOwner.start_background(
                 owner,
                 record("job-1", "echo first; sleep 30", background?: true, timeout_secs: 30)
               )

      assert await_output(owner, "job-1", "first") =~ "first"
      # Reading does not end or consume anything.
      assert {:ok, _view, %{total_bytes: 6}} = JobOwner.output(owner, "job-1")
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a background job reads the input it is sent, and closing input ends a reader", %{
      owner: owner
    } do
      command = "read first; echo got:$first; cat; echo eof"

      assert :ok =
               JobOwner.start_background(
                 owner,
                 record("job-1", command, background?: true, timeout_secs: 30)
               )

      # Input sent before the command starts waits for it.
      assert :ok = JobOwner.send_input(owner, "job-1", "hello\n")
      assert :ok = JobOwner.send_input(owner, "job-1", "rest\n", true)

      assert_receive {:job_settled, "job-1", @epoch, :completed, 0, %{preview: preview}}, 10_000
      assert preview =~ "got:hello"
      assert preview =~ "rest\neof"
    end

    test "a foreground job reads no input", %{owner: owner} do
      record = record("job-1", "cat; echo after-eof", timeout_secs: 30)

      assert {:settled, {:ok, output}, {:completed, 0}} = JobOwner.start_foreground(owner, record)
      assert output =~ "after-eof"
      assert {:error, :job_not_found} = JobOwner.send_input(owner, "job-1", "late")
    end

    test "input to a running foreground job is refused", %{owner: owner} do
      record = record("job-1", "sleep 30", timeout_secs: 30)
      caller = Task.async(fn -> JobOwner.start_foreground(owner, record) end)
      assert_receive {:job_started, "job-1", @epoch}, 5_000

      assert {:error, :no_input} = JobOwner.send_input(owner, "job-1", "x")
      assert :ok = JobOwner.cancel(owner, "job-1")
      assert {:settled, _result, {:cancelled, nil}} = Task.await(caller)
    end
  end

  describe "stop" do
    test "stopping sends TERM to the whole process group, then KILL one second later", %{
      owner: owner
    } do
      dir = Minga.Test.TempDir.create!()

      # The child `sleep` starts before the shell ignores TERM, so it dies on TERM at once; the shell then ignores
      # TERM (as do the sleeps it starts later), so only KILL ends it.
      command =
        "sleep 60 & echo $! > child.pid; trap '' TERM; echo $$ > job.pid; " <>
          "while :; do sleep 0.05; done"

      assert :ok =
               JobOwner.start_background(
                 owner,
                 record("job-1", command, background?: true, cwd: dir, timeout_secs: 30)
               )

      os_pid = await(fn -> read_pid(Path.join(dir, "job.pid")) end)
      child = await(fn -> read_pid(Path.join(dir, "child.pid")) end)

      stopped_at = now_ms()
      assert :ok = JobOwner.cancel(owner, "job-1")

      child_gone_at = await(fn -> if running?(child), do: :alive, else: {:ok, now_ms()} end)
      gone_at = await(fn -> if os_alive?(os_pid), do: :alive, else: {:ok, now_ms()} end)
      assert_receive {:job_settled, "job-1", @epoch, :cancelled, nil, _output}, 5_000

      # TERM reached the whole group: the child ended before KILL was due, and the shell lasted until KILL.
      assert child_gone_at - stopped_at < 900
      assert gone_at - stopped_at >= 900
    end
  end

  describe "start_service/3" do
    test "a service without a readiness condition returns at once and runs with no deadline", %{
      owner: owner
    } do
      assert {:running, :none} =
               JobOwner.start_service(owner, service("job-1", "web", "sleep 30", nil))

      assert {:ok, _view, _summary} = JobOwner.output(owner, "job-1")
      assert :ok = JobOwner.cancel(owner, "job-1")
      assert_receive {:job_settled, "job-1", @epoch, :cancelled, nil, _output}
    end

    test "a service becomes ready when its port accepts connections", %{owner: owner} do
      {:ok, probe} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(probe)
      :ok = :gen_tcp.close(probe)

      parent = self()

      waiter =
        Task.async(fn ->
          JobOwner.start_service(
            owner,
            service("job-1", "api", "sleep 30", %{pattern: nil, port: port})
          )
          |> tap(fn _ -> send(parent, :service_returned) end)
        end)

      assert_receive {:job_started, "job-1", @epoch}, 5_000
      refute_received :service_returned

      {:ok, listener} =
        :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      assert {:running, :ready} = Task.await(waiter, 10_000)
      assert_received {:job_readiness, "job-1", @epoch, :ready}
      :gen_tcp.close(listener)
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a service becomes ready when its output matches the pattern", %{owner: owner} do
      record =
        service("job-1", "web", "sleep 0.2; echo 'listening on 4000'; sleep 30", %{
          pattern: "listening on \\d+",
          port: nil
        })

      assert {:running, :ready} = JobOwner.start_service(owner, record)
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a readiness timeout is reported and leaves the service running", %{owner: owner} do
      record = service("job-1", "web", "echo booting; sleep 30", %{pattern: "never", port: nil})

      assert {:running, :timed_out} =
               JobOwner.start_service(owner, record, readiness_timeout_ms: 300)

      assert_received {:job_readiness, "job-1", @epoch, :timed_out}
      refute_received {:job_settled, "job-1", @epoch, _outcome, _code, _output}
      assert await_output(owner, "job-1", "booting") =~ "booting"
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a service that exits before it is ready returns its end", %{owner: owner} do
      record = service("job-1", "web", "echo boom; exit 3", %{pattern: "ready", port: nil})

      assert {:settled, {:ok, output}, {:failed, 3}} = JobOwner.start_service(owner, record)
      assert output =~ "boom"
    end
  end

  describe "owner death" do
    test "a killed owner takes its running job's OS process with it", %{owner: owner} do
      dir = Minga.Test.TempDir.create!()
      pid_file = Path.join(dir, "job.pid")

      record =
        record("job-1", "echo $$ > job.pid; exec sleep 60",
          background?: true,
          cwd: dir,
          timeout_secs: 60
        )

      assert :ok = JobOwner.start_background(owner, record)

      os_pid =
        await(fn ->
          with {:ok, bytes} <- File.read(pid_file),
               pid when pid != "" <- String.trim(bytes) do
            {:ok, pid}
          end
        end)

      assert os_alive?(os_pid)

      ref = Process.monitor(owner)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^ref, :process, ^owner, :killed}, 1_000

      assert await(fn -> if os_alive?(os_pid), do: :error, else: {:ok, :gone} end) == :gone
    end
  end

  describe "reap_all/1" do
    test "kills running jobs without reporting ends and errors foreground callers", %{
      owner: owner
    } do
      assert :ok =
               JobOwner.start_background(
                 owner,
                 record("job-1", "sleep 60", background?: true, timeout_secs: 60)
               )

      foreground = record("job-2", "sleep 60", timeout_secs: 60)
      caller = Task.async(fn -> JobOwner.start_foreground(owner, foreground) end)
      assert_receive {:job_started, "job-2", @epoch}, 5_000

      assert :ok = JobOwner.reap_all(owner)
      assert {:error, :session_terminated} = Task.await(caller)
      refute_received {:job_settled, _id, _epoch, _outcome, _code, _output}

      # Reaped ids no longer occupy the owner.
      assert :ok =
               JobOwner.start_background(owner, record("job-1", "echo y", background?: true))
    end
  end

  defp record(id, command, opts \\ []) do
    spec = %{
      command: command,
      cwd: Keyword.get(opts, :cwd, "/tmp"),
      background?: Keyword.get(opts, :background?, false),
      timeout_secs: Keyword.get(opts, :timeout_secs, 10)
    }

    Record.admit(id, Keyword.get(opts, :epoch, @epoch), spec, DateTime.utc_now())
  end

  defp service(id, name, command, ready) do
    spec = %{
      command: command,
      cwd: "/tmp",
      background?: false,
      timeout_secs: 10,
      name: name,
      ready: ready
    }

    Record.admit(id, @epoch, spec, DateTime.utc_now())
  end

  # The owner appends a job's output when it handles the job's Port data, so wait on its handled messages.
  defp await_output(owner, id, expected) do
    HandledObserver.await_any([owner], fn ->
      case live_output(owner, id, expected) do
        {:ok, view} -> view
        _waiting -> nil
      end
    end)
  end

  defp live_output(owner, id, expected) do
    case JobOwner.output(owner, id) do
      {:ok, view, _summary} -> if view =~ expected, do: {:ok, view}, else: :waiting
      other -> other
    end
  end

  defp read_pid(path) do
    with {:ok, bytes} <- File.read(path),
         pid when pid != "" <- String.trim(bytes) do
      {:ok, pid}
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Waits on OS facts the BEAM is never told about: a pid file a job writes, or an OS process ending.
  @spec await((-> {:ok, term()} | term()), non_neg_integer()) :: term()
  defp await(check, attempts \\ 500) do
    case check.() do
      {:ok, value} ->
        value

      _not_yet when attempts > 0 ->
        Process.sleep(10)
        await(check, attempts - 1)

      other ->
        flunk("condition not met: #{inspect(other)}")
    end
  end

  # A killed child stays a zombie until its shell reaps it, so ask for its state rather than whether its pid exists.
  @spec running?(String.t()) :: boolean()
  defp running?(os_pid) do
    case System.cmd("ps", ["-o", "stat=", "-p", os_pid], stderr_to_stdout: true) do
      {stat, 0} -> not String.starts_with?(String.trim(stat), "Z")
      {_none, _code} -> false
    end
  end

  @spec os_alive?(String.t()) :: boolean()
  defp os_alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))
end
