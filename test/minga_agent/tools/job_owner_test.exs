defmodule MingaAgent.Tools.JobOwnerTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias Minga.Test.FakeCommand
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.JobOwner

  # Jobs run through the real shell tool, but the command is a fake that reports output, exit and timeouts only when
  # the test sends them. `JobOwnerProcessTest` proves that stopping a job or losing its owner kills the real process
  # group.

  @epoch 3
  @moduletag :tmp_dir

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

  setup %{tmp_dir: cwd} do
    # The test process stands in for the Session and receives the owner's reports.
    owner = start_supervised!({JobOwner, session: self(), epoch: @epoch})
    %{owner: owner, id: make_ref(), cwd: cwd}
  end

  describe "start_foreground/3" do
    test "runs the job, returns the shell result, and reports start and end", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      caller = start_foreground(owner, record(cwd, "job-1", "echo hello"), id)
      pid = await_command(id)
      feed(pid, id, "hello\n")
      FakeCommand.emit(pid, id, {:exit_status, 0})

      assert {:settled, {:ok, output}, {:completed, 0}} = Task.await(caller, wait_timeout())
      assert output =~ "hello"
      assert_received {:job_started, "job-1", @epoch}
      assert_received {:job_settled, "job-1", @epoch, :completed, 0, %{preview: preview}}
      assert preview =~ "hello"
    end

    test "a nonzero exit settles as failed with the observed exit code", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      caller = start_foreground(owner, record(cwd, "job-1", "make test"), id)
      pid = await_command(id)
      feed(pid, id, "PASS\n")
      FakeCommand.emit(pid, id, {:exit_status, 42})

      assert {:settled, {:ok, output}, {:failed, 42}} = Task.await(caller, wait_timeout())
      assert output =~ "PASS"
      assert_received {:job_settled, "job-1", @epoch, :failed, 42, _output}
    end

    test "capture failure keeps the preview and distinguishes zero, nonzero, and absent exits", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      quota = start_supervised!({ArtifactQuota, root: cwd, synchronous: :off})
      fail_on_append = :atomics.new(1, [])

      disk_failure = fn
        :before_blob_rename ->
          if :atomics.get(fail_on_append, 1) == 0, do: {:error, :enospc}, else: :ok

        :before_blob_write ->
          if :atomics.get(fail_on_append, 1) == 1, do: {:error, :enospc}, else: :ok

        _ ->
          :ok
      end

      store =
        start_supervised!(
          {ArtifactStore,
           root: cwd,
           quota: quota,
           session_id: "job-output",
           synchronous: :off,
           fault_injector: disk_failure}
        )

      for {status, outcome} <- [{0, :completed}, {7, :failed}] do
        job_id = "job-#{status}"

        caller =
          start_foreground(owner, record(cwd, job_id, "echo hello"), id,
            artifact_store: store,
            capture_key: {:delivery, "checkpoint", job_id}
          )

        pid = await_command(id)
        feed(pid, id, "hello\n")
        FakeCommand.emit(pid, id, {:exit_status, status})

        assert {:settled,
                {:error, %Output{capture: {:incomplete, :disk_full}, reference: nil, view: view}},
                {^outcome, ^status}} = Task.await(caller, wait_timeout())

        assert view == "hello\n"
        assert_received {:job_settled, ^job_id, @epoch, ^outcome, ^status, %{preview: ^view}}
      end

      caller =
        start_foreground(owner, record(cwd, "unobserved", "echo hello"), id,
          artifact_store: store,
          capture_key: {:delivery, "checkpoint", "unobserved"}
        )

      pid = await_command(id)
      feed(pid, id, "hello\n")
      # Capture can stop the command before the exit callback has any status to report.
      :atomics.put(fail_on_append, 1, 1)
      FakeCommand.emit(pid, id, {:data, "more output\n"})

      assert {:settled,
              {:error,
               %Output{capture: {:incomplete, :disk_full}, reference: reference, view: view}},
              {:failed, nil}} = Task.await(caller, wait_timeout())

      assert reference.bytes == byte_size("hello\n")
      assert view =~ "hello\n"
      assert_received {:fake_command, ^id, :stopped}

      assert_received {:job_settled, "unobserved", @epoch, :failed, nil,
                       %{preview: ^view, reference: ^reference}}
    end

    test "at its deadline a job is stopped and settles as timeout, keeping its output", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      clock = :atomics.new(1, signed: true)
      opts = [monotonic_ms: fn -> :atomics.get(clock, 1) end]

      caller =
        start_foreground(owner, record(cwd, "job-1", "make test", timeout_secs: 15), id, opts)

      pid = await_command(id)
      feed(pid, id, "started")

      # The deadline passes on the job's clock, and the command's next wait ends.
      :atomics.put(clock, 1, 15_000)
      FakeCommand.emit(pid, id, :timeout)

      assert {:settled, {:error, {:incomplete, :timeout, "started"}}, {:timeout, nil}} =
               Task.await(caller, wait_timeout())

      assert_received {:fake_command, ^id, :stopped}
      assert_received {:job_settled, "job-1", @epoch, :timeout, nil, _output}
    end

    test "a crashed job task settles as crashed and errors the caller", %{owner: owner, cwd: cwd} do
      record = record(cwd, "job-1", "ignored")

      assert {:settled, {:error, message}, {:crashed, nil}} =
               JobOwner.start_foreground(owner, record, process_backend: CrashBackend)

      assert message =~ "backend_crashed"
      assert_received {:job_settled, "job-1", @epoch, :crashed, nil, _output}
    end
  end

  describe "start_background/3" do
    test "returns once the task runs and reports its end later", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      assert :ok = start_background(owner, record(cwd, "job-1", "make", background?: true), id)
      assert_received {:job_started, "job-1", @epoch}

      pid = await_command(id)
      refute_received {:job_settled, "job-1", @epoch, _outcome, _code, _output}
      FakeCommand.emit(pid, id, {:exit_status, 0})
      assert_receive {:job_settled, "job-1", @epoch, :completed, 0, _output}
    end

    test "a nonzero exit fails the job and reports the real exit code", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      assert :ok = start_background(owner, record(cwd, "job-1", "make", background?: true), id)
      pid = await_command(id)
      feed(pid, id, "PASS\n")
      FakeCommand.emit(pid, id, {:exit_status, 42})

      assert_receive {:job_settled, "job-1", @epoch, :failed, 42, %{preview: preview}}
      assert preview =~ "PASS"
    end
  end

  describe "start checks" do
    test "refuses a record admitted under another epoch", %{owner: owner, id: id, cwd: cwd} do
      stale = record(cwd, "job-1", "echo never", epoch: @epoch - 1)

      assert {:error, :stale_epoch} = JobOwner.start_foreground(owner, stale, run_opts(id))
      refute_received {:job_started, _id, _epoch}
      refute_received {:fake_command, ^id, :started, _info}
    end

    test "refuses to run the same job id twice", %{owner: owner, id: id, cwd: cwd} do
      record = record(cwd, "job-1", "serve", background?: true)

      assert :ok = start_background(owner, record, id)
      assert {:error, :already_running} = start_background(owner, record, id)
    end
  end

  describe "cancel/2" do
    test "kills a running job and reports it cancelled", %{owner: owner, id: id, cwd: cwd} do
      assert :ok = start_background(owner, record(cwd, "job-1", "serve", background?: true), id)
      await_command(id)

      assert :ok = JobOwner.cancel(owner, "job-1")
      assert_received {:job_settled, "job-1", @epoch, :cancelled, nil, _output}
    end

    test "errors a waiting foreground caller when its job is cancelled", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      caller = start_foreground(owner, record(cwd, "job-1", "serve"), id)
      await_command(id)

      assert :ok = JobOwner.cancel(owner, "job-1")

      assert {:settled, {:error, "job cancelled"}, {:cancelled, nil}} =
               Task.await(caller, wait_timeout())
    end

    test "returns not found for an ended or unknown job", %{owner: owner, id: id, cwd: cwd} do
      assert :ok =
               start_background(owner, record(cwd, "job-1", "echo fast", background?: true), id)

      FakeCommand.emit(await_command(id), id, {:exit_status, 0})
      assert_receive {:job_settled, "job-1", @epoch, _outcome, _code, _output}

      assert {:error, :job_not_found} = JobOwner.cancel(owner, "job-1")
      assert {:error, :job_not_found} = JobOwner.cancel(owner, "nonexistent")
    end

    test "a start that arrives after its cancel is refused and never runs", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      assert {:error, :job_not_found} = JobOwner.cancel(owner, "job-1")

      assert {:error, :cancelled} =
               start_background(owner, record(cwd, "job-1", "echo late", background?: true), id)

      refute_received {:job_started, "job-1", @epoch}
      refute_received {:fake_command, ^id, :started, _info}
    end
  end

  describe "auto-background" do
    test "a foreground job still running at the threshold returns its id and keeps running", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      caller = start_foreground(owner, record(cwd, "job-1", "make", timeout_secs: 30), id)
      pid = await_command(id)
      feed(pid, id, "started\n")

      # The threshold timer's message, delivered by the test instead of the clock.
      send(owner, {:auto_background, "job-1"})

      assert {:backgrounded, "job-1"} = Task.await(caller, wait_timeout())
      assert_receive {:job_backgrounded, "job-1", @epoch}
      assert {:ok, view, _summary} = JobOwner.output(owner, "job-1")
      assert view =~ "started"

      feed(pid, id, "done\n")
      FakeCommand.emit(pid, id, {:exit_status, 0})
      assert_receive {:job_settled, "job-1", @epoch, :completed, 0, %{preview: preview}}
      assert preview =~ "done"
    end

    test "a job that ends before the threshold is never moved", %{owner: owner, id: id, cwd: cwd} do
      caller = start_foreground(owner, record(cwd, "job-1", "echo quick"), id)
      FakeCommand.emit(await_command(id), id, {:exit_status, 0})
      assert {:settled, {:ok, _output}, {:completed, 0}} = Task.await(caller, wait_timeout())

      send(owner, {:auto_background, "job-1"})
      Call.state(owner)
      refute_received {:job_backgrounded, "job-1", @epoch}
    end
  end

  describe "live output and input" do
    test "a running job's output can be read while it runs", %{owner: owner, id: id, cwd: cwd} do
      assert :ok = start_background(owner, record(cwd, "job-1", "serve", background?: true), id)
      feed(await_command(id), id, "first\n")

      assert {:ok, view, %{total_bytes: 6}} = JobOwner.output(owner, "job-1")
      assert view =~ "first"
      # Reading does not end or consume anything.
      assert {:ok, ^view, %{total_bytes: 6}} = JobOwner.output(owner, "job-1")
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "input sent before the command starts waits for it, and later input goes straight through",
         %{
           owner: owner,
           id: id,
           cwd: cwd
         } do
      record = record(cwd, "job-1", "read first; cat", background?: true)
      backend = FakeCommand.backend(id, hold_start: true)
      assert :ok = JobOwner.start_background(owner, record, command_backend: backend)
      assert_receive {:fake_command, ^id, :started, %{pid: pid, opts: opts}}
      assert opts[:input?] == true

      assert :ok = JobOwner.send_input(owner, "job-1", "hello\n")
      assert :ok = JobOwner.send_input(owner, "job-1", "rest\n")
      refute_received {:fake_command, ^id, :input, _data, _close?}

      FakeCommand.emit(pid, id, :start)
      assert_receive {:fake_command, ^id, :waiting}
      assert_receive {:fake_command, ^id, :input, "hello\n", false}
      assert_receive {:fake_command, ^id, :input, "rest\n", false}

      assert :ok = JobOwner.send_input(owner, "job-1", "last\n", true)
      assert_received {:fake_command, ^id, :input, "last\n", true}
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "input closed before the command starts refuses more input", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      record = record(cwd, "job-1", "cat", background?: true)
      backend = FakeCommand.backend(id, hold_start: true)
      assert :ok = JobOwner.start_background(owner, record, command_backend: backend)
      assert_receive {:fake_command, ^id, :started, _info}

      assert :ok = JobOwner.send_input(owner, "job-1", "only\n", true)
      assert {:error, :input_closed} = JobOwner.send_input(owner, "job-1", "more\n")
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a foreground job reads no input, and input to it is refused", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      caller = start_foreground(owner, record(cwd, "job-1", "cat", timeout_secs: 30), id)
      assert_receive {:fake_command, ^id, :started, %{pid: pid, opts: opts}}
      assert opts[:input?] == false

      assert {:error, :no_input} = JobOwner.send_input(owner, "job-1", "x")
      FakeCommand.emit(pid, id, {:exit_status, 0})
      assert {:settled, {:ok, _output}, {:completed, 0}} = Task.await(caller, wait_timeout())
      assert {:error, :job_not_found} = JobOwner.send_input(owner, "job-1", "late")
    end
  end

  describe "start_service/3" do
    test "a service without a readiness condition returns at once and runs with no deadline", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      assert {:running, :none} =
               JobOwner.start_service(
                 owner,
                 service(cwd, "job-1", "web", "serve", nil),
                 run_opts(id)
               )

      await_command(id)
      assert {:ok, _view, _summary} = JobOwner.output(owner, "job-1")
      assert :ok = JobOwner.cancel(owner, "job-1")
      assert_receive {:job_settled, "job-1", @epoch, :cancelled, nil, _output}
    end

    test "a service becomes ready when its port accepts connections", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      {:ok, probe} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(probe)
      :ok = :gen_tcp.close(probe)

      waiter =
        start_service(
          owner,
          service(cwd, "job-1", "api", "serve", %{pattern: nil, port: port}),
          id
        )

      await_command(id)
      assert Task.yield(waiter, 0) == nil

      {:ok, listener} =
        :gen_tcp.listen(port, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      # The owner's prober retries until the port accepts a connection.
      assert {:running, :ready} = Task.await(waiter, wait_timeout())
      assert_received {:job_readiness, "job-1", @epoch, :ready}
      :gen_tcp.close(listener)
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a service becomes ready when its output matches the pattern, even split across chunks",
         %{
           owner: owner,
           id: id,
           cwd: cwd
         } do
      record = service(cwd, "job-1", "web", "serve", %{pattern: "listening on \\d+", port: nil})
      waiter = start_service(owner, record, id)
      pid = await_command(id)

      feed(pid, id, "booting\nlistening on ")
      assert Task.yield(waiter, 0) == nil
      FakeCommand.emit(pid, id, {:data, "4000\n"})

      assert {:running, :ready} = Task.await(waiter, wait_timeout())
      assert_received {:job_readiness, "job-1", @epoch, :ready}
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a readiness timeout is reported and leaves the service running", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      record = service(cwd, "job-1", "web", "serve", %{pattern: "never", port: nil})
      waiter = start_service(owner, record, id)
      feed(await_command(id), id, "booting\n")

      # The readiness timer's message, delivered by the test instead of the clock.
      send(owner, {:readiness_timeout, "job-1"})

      assert {:running, :timed_out} = Task.await(waiter, wait_timeout())
      assert_received {:job_readiness, "job-1", @epoch, :timed_out}
      refute_received {:job_settled, "job-1", @epoch, _outcome, _code, _output}
      assert {:ok, view, _summary} = JobOwner.output(owner, "job-1")
      assert view =~ "booting"
      assert :ok = JobOwner.cancel(owner, "job-1")
    end

    test "a service that exits before it is ready returns its end", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      waiter =
        start_service(
          owner,
          service(cwd, "job-1", "web", "serve", %{pattern: "ready", port: nil}),
          id
        )

      pid = await_command(id)
      feed(pid, id, "boom\n")
      FakeCommand.emit(pid, id, {:exit_status, 3})

      assert {:settled, {:ok, output}, {:failed, 3}} = Task.await(waiter, wait_timeout())
      assert output =~ "boom"
    end
  end

  describe "reap_all/1" do
    test "kills running jobs without reporting ends and errors foreground callers", %{
      owner: owner,
      id: id,
      cwd: cwd
    } do
      assert :ok = start_background(owner, record(cwd, "job-1", "serve", background?: true), id)
      await_command(id)

      foreground_id = make_ref()
      caller = start_foreground(owner, record(cwd, "job-2", "serve"), foreground_id)
      await_command(foreground_id)

      assert :ok = JobOwner.reap_all(owner)
      assert {:error, :session_terminated} = Task.await(caller, wait_timeout())
      refute_received {:job_settled, _id, _epoch, _outcome, _code, _output}

      # Reaped ids no longer occupy the owner.
      assert :ok =
               start_background(
                 owner,
                 record(cwd, "job-1", "echo y", background?: true),
                 make_ref()
               )
    end
  end

  defp run_opts(id, extra \\ []), do: [command_backend: FakeCommand.backend(id)] ++ extra

  # The test process is the Session, so a blocking start runs in a task while the test drives the command.
  defp start_foreground(owner, record, id, extra \\ []) do
    opts = run_opts(id, extra)
    Task.async(fn -> JobOwner.start_foreground(owner, record, opts) end)
  end

  defp start_background(owner, record, id),
    do: JobOwner.start_background(owner, record, run_opts(id))

  defp start_service(owner, record, id) do
    opts = run_opts(id)
    Task.async(fn -> JobOwner.start_service(owner, record, opts) end)
  end

  # Waits until the job's command has started and is waiting for its first event; returns the process running it.
  defp await_command(id) do
    assert_receive {:fake_command, ^id, :started, %{pid: pid}}
    assert_receive {:fake_command, ^id, :waiting}
    pid
  end

  # Delivers output and waits until the job has handled it.
  defp feed(pid, id, data) do
    FakeCommand.emit(pid, id, {:data, data})
    assert_receive {:fake_command, ^id, :waiting}
    :ok
  end

  defp record(cwd, id, command, opts \\ []) do
    spec = %{
      command: command,
      cwd: cwd,
      background?: Keyword.get(opts, :background?, false),
      timeout_secs: Keyword.get(opts, :timeout_secs, 10)
    }

    Record.admit(id, Keyword.get(opts, :epoch, @epoch), spec, DateTime.utc_now())
  end

  defp service(cwd, id, name, command, ready) do
    spec = %{
      command: command,
      cwd: cwd,
      background?: false,
      timeout_secs: 10,
      name: name,
      ready: ready
    }

    Record.admit(id, @epoch, spec, DateTime.utc_now())
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
