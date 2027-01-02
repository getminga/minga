defmodule MingaAgent.SessionJobOwnerTest do
  # Starts real Session and JobOwner GenServers that share process state.
  use Minga.Test.SessionCase, async: false

  alias Minga.Test.HandledObserver
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tools.JobOwner

  # Runs jobs in the BEAM so these tests start no OS processes.
  defmodule InstantBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell("block", _cwd, _timeout_secs, opts) do
      if observer = Keyword.get(opts, :observer), do: send(observer, :block_started)

      receive do
        :never_sent -> {:ok, ""}
      end
    end

    def shell("wait", _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_data).("waiting\n")
      send(Keyword.fetch!(opts, :observer), {:waiting, self()})

      receive do
        :release ->
          Keyword.fetch!(opts, :on_exit_status).(0)
          {:ok, "released"}
      end
    end

    def shell(command, _cwd, _timeout_secs, opts) do
      Keyword.fetch!(opts, :on_exit_status).(3)
      {:ok, "ran #{command}"}
    end
  end

  @backend [process_backend: InstantBackend]

  defp spec(command, background? \\ false),
    do: %{command: command, cwd: "/tmp", background?: background?, timeout_secs: 30}

  defp start_session(opts \\ []),
    do: start_test_session([provider: Minga.Test.StubProvider, provider_opts: []] ++ opts)

  describe "admission" do
    test "admits a running job under the owner's epoch and returns the owner" do
      session = start_session()

      assert {:ok, %Record{id: "job-1", status: :running} = record, owner} =
               Session.admit_job(session, spec("make test"))

      assert is_pid(owner)
      assert {:ok, ^record} = Session.job(session, "job-1")
      assert Session.jobs(session) == [record]
    end

    test "refuses past the running limit with a typed error" do
      session = start_session()

      for _i <- 1..8, do: assert({:ok, _record, _owner} = Session.admit_job(session, spec("x")))

      assert {:error, {:job_limit, :session, 8}} = Session.admit_job(session, spec("x"))
    end

    test "refuses without a job owner" do
      session = start_session(start_job_owner?: false)
      assert {:error, :no_job_owner} = Session.admit_job(session, spec("make test"))
    end

    test "a caller that exits before starting its job cannot hold a running slot" do
      session = start_session()
      parent = self()

      {caller, ref} =
        spawn_monitor(fn ->
          send(parent, {:admitted, Session.admit_job(session, spec("make test"))})
        end)

      assert_receive {:admitted, {:ok, %Record{id: id}, _owner}}
      assert_receive {:DOWN, ^ref, :process, ^caller, :normal}

      assert await_job(
               session,
               id,
               &match?({:ok, %Record{status: {:terminal, :cancelled, nil}}}, &1)
             )
    end
  end

  describe "caller exit" do
    test "killing a foreground caller cancels its running job" do
      session = start_session()
      parent = self()

      caller =
        spawn(fn ->
          {:ok, record, owner} = Session.admit_job(session, spec("block"))
          send(parent, {:admitted, record})
          JobOwner.start_foreground(owner, record, [observer: parent] ++ @backend)
        end)

      assert_receive {:admitted, %Record{id: id}}
      assert_receive :block_started

      Process.exit(caller, :kill)

      assert await_job(
               session,
               id,
               &match?({:ok, %Record{status: {:terminal, :cancelled, nil}}}, &1)
             )

      assert {:ok, _record, _owner} = Session.admit_job(session, spec("x"))
    end
  end

  describe "settlement" do
    test "a foreground job settles with its exit code and owes no notice" do
      session = start_session()
      {:ok, record, owner} = Session.admit_job(session, spec("make test"))

      assert {:settled, {:ok, "ran make test"}, {:failed, 3}} =
               JobOwner.start_foreground(owner, record, @backend)

      assert {:ok,
              %Record{status: {:terminal, :failed, 3}, preview: "ran make test", notice: :none}} =
               Session.job(session, record.id)
    end

    test "a background job that settles while idle is delivered and shown without a prompt" do
      session = start_subscribed_session(Minga.Test.SessionMockProvider)
      {:ok, record, owner} = Session.admit_job(session, spec("make build", true))
      assert :ok = JobOwner.start_background(owner, record, @backend)

      assert await_job(session, record.id, &match?({:ok, %Record{notice: :delivered}}, &1))

      assert Enum.any?(Session.messages(session), fn
               {:tool_call,
                %MingaAgent.ToolCall{
                  name: "background_job",
                  status: :error,
                  is_error: true,
                  args: %{
                    "job_id" => "job-1",
                    "summary" => "Build failed · exit 3 · output unavailable"
                  },
                  result: "ran make build\n\nOutput unavailable."
                }} ->
                 true

               _other ->
                 false
             end)

      refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))
    end
  end

  describe "job admission reports after a new conversation" do
    for {event, background?, expected_background?, expected_status} <- [
          {:job_started, true, true, :running},
          {:job_backgrounded, false, true, :running},
          {:job_settled, false, false, {:terminal, :completed, 0}}
        ] do
      test "#{event} releases the caller monitor only for the matching epoch" do
        session = start_session()
        event = unquote(event)
        job_spec = spec("x", unquote(background?))
        {:ok, %Record{id: id, epoch: old_epoch}, _owner} = Session.admit_job(session, job_spec)

        assert :ok = Session.new_session(session)

        {:ok, %Record{id: ^id, epoch: epoch} = replacement, _owner} =
          Session.admit_job(session, job_spec)

        assert epoch > old_epoch
        assert session in elem(Process.info(self(), :monitored_by), 1)

        send(session, job_report(event, id, old_epoch))
        assert {:ok, ^replacement} = Session.job(session, id)
        assert session in elem(Process.info(self(), :monitored_by), 1)

        send(session, job_report(event, id, epoch))

        assert {:ok,
                %Record{
                  status: unquote(Macro.escape(expected_status)),
                  background?: unquote(expected_background?)
                }} = Session.job(session, id)

        refute session in elem(Process.info(self(), :monitored_by), 1)
      end
    end
  end

  describe "auto-background" do
    test "a foreground job moved to the background owes a notice that is delivered when it ends" do
      session = start_subscribed_session(Minga.Test.SessionMockProvider)
      {:ok, record, owner} = Session.admit_job(session, spec("wait"))

      assert {:backgrounded, "job-1"} =
               JobOwner.start_foreground(
                 owner,
                 record,
                 @backend ++ [observer: self(), auto_background_ms: 50]
               )

      assert_receive {:waiting, task}

      assert await_job(session, "job-1", &match?({:ok, %Record{background?: true}}, &1))

      assert {:ok, "waiting\n", _summary} = Session.job_live_output(session, "job-1")
      send(task, :release)

      assert await_job(
               session,
               "job-1",
               &match?({:ok, %Record{status: {:terminal, :completed, 0}, notice: :delivered}}, &1)
             )
    end
  end

  describe "services" do
    test "starting a service under a running name returns service_already_running and keeps the running service" do
      session = start_session()
      service = Map.merge(spec("block"), %{name: "web", ready: nil})

      {:ok, first, owner} = Session.admit_job(session, service)
      assert {:running, :none} = JobOwner.start_service(owner, first, @backend)

      assert {:error, {:service_already_running, "web"}} = Session.admit_job(session, service)

      assert {:ok, %Record{status: :running, name: "web", timeout_secs: :infinity}} =
               Session.job(session, first.id)
    end
  end

  describe "services at the running limit" do
    test "running limit and duplicate service rejection leave the running service alone" do
      session = start_session()
      service = Map.merge(spec("block"), %{name: "web", ready: nil})
      other_service = Map.merge(spec("block"), %{name: "api", ready: nil})

      {:ok, first, owner} = Session.admit_job(session, service)
      assert {:running, :none} = JobOwner.start_service(owner, first, @backend)
      for _i <- 1..7, do: assert({:ok, _record, _owner} = Session.admit_job(session, spec("x")))

      assert {:error, {:service_already_running, "web"}} = Session.admit_job(session, service)
      assert {:error, {:job_limit, :session, 8}} = Session.admit_job(session, other_service)
      assert {:ok, %Record{status: :running}} = Session.job(session, first.id)
    end
  end

  describe "status for the frontends" do
    test "subscribers are told about running and ended jobs as they start and end" do
      session = start_subscribed_session(Minga.Test.SessionMockProvider)
      {:ok, record, owner} = Session.admit_job(session, spec("block", true))

      assert_receive {:agent_event, ^session,
                      {:jobs_changed, [%Record{id: "job-1", status: :running}]}}

      assert :ok = JobOwner.start_background(owner, record, @backend)
      assert :ok = Session.cancel_job(session, record.id)

      assert_receive {:agent_event, ^session,
                      {:jobs_changed,
                       [%Record{id: "job-1", status: {:terminal, :cancelled, nil}}]}}
    end
  end

  describe "cancel_job/2" do
    test "cancels a running job through the owner" do
      session = start_session()
      {:ok, record, owner} = Session.admit_job(session, spec("block", true))
      assert :ok = JobOwner.start_background(owner, record, @backend)

      assert :ok = Session.cancel_job(session, record.id)

      # The idle session delivers the cancelled job's notice in the same update that settles it.
      assert {:ok, %Record{status: {:terminal, :cancelled, nil}, notice: :delivered}} =
               Session.job(session, record.id)

      assert {:error, :already_terminal} = Session.cancel_job(session, record.id)
      assert {:error, :job_not_found} = Session.cancel_job(session, "job-99")
    end

    test "correlated cancel_job/4 rejects wrong session_id or stale epoch" do
      session = start_session()
      session_id = Session.session_id(session)
      {:ok, record, owner} = Session.admit_job(session, spec("block", true))
      assert :ok = JobOwner.start_background(owner, record, @backend)

      assert {:error, :stale_session} =
               Session.cancel_job(session, "wrong-session", record.id, record.epoch)

      assert {:error, :stale_job} =
               Session.cancel_job(session, session_id, record.id, record.epoch + 1)

      assert {:ok, %Record{status: :running}} = Session.job(session, record.id)
      assert :ok = Session.cancel_job(session, session_id, record.id, record.epoch)

      assert {:error, :already_terminal} =
               Session.cancel_job(session, session_id, record.id, record.epoch)
    end

    test "editor_snapshot includes jobs and read_job_output/read_checklist_output enforce identity" do
      session = start_session()
      session_id = Session.session_id(session)
      {:ok, record, _owner} = Session.admit_job(session, spec("echo hi", true))

      snapshot = Session.editor_snapshot(session)
      assert [%Record{id: job_id, epoch: epoch}] = snapshot.jobs
      assert job_id == record.id
      assert epoch == record.epoch

      {:ok, token} = MingaAgent.Tool.Output.Reference.token(session_id, String.duplicate("e", 32))

      {:ok, ref} =
        MingaAgent.Tool.Output.Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: 2,
          sha256: MingaAgent.Tool.Output.Reference.digest("ok")
        )

      {:ok, range} = MingaAgent.Tool.Output.Range.new(:requested, :bytes, 0, 2, 2)

      assert {:error, :stale_target} =
               Session.read_job_output(session, "other-session", job_id, epoch, ref, range)

      assert {:error, :output_changed} =
               Session.read_job_output(session, session_id, job_id, epoch + 1, ref, range)

      assert {:error, :output_unavailable} =
               Session.read_job_output(session, session_id, "job-999", epoch, ref, range)

      assert {:error, :output_unavailable} =
               Session.read_checklist_output(snapshot.connection.target, "missing", ref, range)
    end
  end

  describe "JobOwner death" do
    test "interrupts running jobs and serves the next job from a new owner and epoch" do
      session = start_session()
      {:ok, background, owner} = Session.admit_job(session, spec("block", true))
      assert :ok = JobOwner.start_background(owner, background, @backend)
      {:ok, foreground, ^owner} = Session.admit_job(session, spec("x"))

      Process.exit(owner, :kill)

      assert await_job(
               session,
               background.id,
               &match?({:ok, %Record{status: {:interrupted, :owner_down}}}, &1)
             )

      assert {:ok, %Record{notice: :delivered}} = Session.job(session, background.id)

      assert {:ok, %Record{status: {:interrupted, :owner_down}, notice: :none}} =
               Session.job(session, foreground.id)

      assert {:ok, next, new_owner} = Session.admit_job(session, spec("make test"))
      assert new_owner != owner
      assert next.epoch > background.epoch

      assert {:settled, {:ok, "ran make test"}, {:failed, 3}} =
               JobOwner.start_foreground(new_owner, next, @backend)

      # A late terminal report cannot revive a job that was already interrupted.
      send(session, {:job_settled, background.id, background.epoch, :completed, 0, %{}})

      assert {:ok, %Record{status: {:interrupted, :owner_down}}} =
               Session.job(session, background.id)
    end
  end

  describe "teardown" do
    test "session stops its JobOwner when it terminates" do
      session = start_session()
      {:ok, _record, owner} = Session.admit_job(session, spec("x"))
      session_ref = Process.monitor(session)
      owner_ref = Process.monitor(owner)

      GenServer.stop(session, :normal)
      assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _reason}
    end

    test "session terminates cleanly without a JobOwner" do
      session = start_session(start_job_owner?: false)
      ref = Process.monitor(session)

      GenServer.stop(session, :normal)
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end
  end

  defp job_report(:job_settled, id, epoch),
    do: {:job_settled, id, epoch, :completed, 0, %{reference: nil, preview: nil}}

  defp job_report(event, id, epoch), do: {event, id, epoch}

  # Waits on the Session's handled messages until its public view of job `id` matches, including after a runtime-sent
  # DOWN.
  @spec await_job(pid(), String.t(), ({:ok, Record.t()} | {:error, term()} -> boolean())) ::
          boolean()
  defp await_job(session, id, fun) do
    HandledObserver.await_any([session], fn -> fun.(Session.job(session, id)) end)
  end
end
