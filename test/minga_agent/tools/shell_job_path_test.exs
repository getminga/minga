defmodule MingaAgent.Tools.ShellJobPathTest do
  # The canonical shell callback saves dirty buffers through the global Buffer.Registry.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.FakeCommand
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.UnavailableSandboxBackend
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Session
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Test.JobSessionStub
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tools
  alias MingaAgent.Tools.ProcessBackend.System, as: SystemProcessBackend

  defmodule ProbeBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    # Records each run in the command's cwd, which is the test's tmp_dir.
    def shell(command, cwd, _timeout_secs, opts) do
      File.write!(Path.join(cwd, "backend-runs"), command <> "\n", [:append])
      if report = Keyword.get(opts, :on_exit_status), do: report.(7)
      {:ok, "probe output\n[exit code: 7]"}
    end
  end

  setup do
    root = Minga.Test.TempDir.create!()

    quota =
      start_supervised!(
        Supervisor.child_spec({ArtifactQuota, root: root, synchronous: :off},
          id: make_ref(),
          restart: :temporary
        )
      )

    store =
      start_supervised!(
        Supervisor.child_spec(
          {ArtifactStore, root: root, quota: quota, session_id: "job-path", synchronous: :off},
          id: make_ref(),
          restart: :temporary
        )
      )

    session = start_supervised!({JobSessionStub, observer: self()}, id: make_ref())

    options = start_supervised!({Options, name: nil, events_registry: nil})
    %{root: root, store: store, session: session, options: options}
  end

  test "a foreground shell call runs as a job the session records with its exit code",
       %{session: session} = ctx do
    shell = shell_callback(ctx, JobSessionStub.metadata(ctx.session))

    assert {:ok, _output} = shell.(%{"command" => "make test"})
    assert backend_runs(ctx) == ["make test"]
    assert_receive {:job_settled, ^session, _id}

    assert [%Record{background?: false, status: {:terminal, :failed, 7}, notice: :none}] =
             Session.jobs(ctx.session)
  end

  test "a background shell call returns the handle the session admitted", ctx do
    shell = shell_callback(ctx, JobSessionStub.metadata(ctx.session))

    assert {:ok, message} = shell.(%{"command" => "make serve", "background" => true})
    assert [%Record{background?: true, id: id}] = Session.jobs(ctx.session)
    assert message =~ id
  end

  test "job_status and job_output read the session's record", %{session: session} = ctx do
    metadata = JobSessionStub.metadata(ctx.session)
    assert {:ok, _output} = shell_callback(ctx, metadata).(%{"command" => "make test"})
    [%Record{id: id}] = Session.jobs(ctx.session)
    assert_receive {:job_settled, ^session, ^id}

    assert {:ok, status} = tool_callback(ctx, "job_status", metadata).(%{"job_id" => id})
    assert status =~ "Status: failed"
    assert status =~ "Exit code: 7"

    assert {:ok, output} = tool_callback(ctx, "job_output", metadata).(%{"job_id" => id})
    assert output =~ "probe output"
    assert output =~ "Full output reference for fetch_output"
  end

  test "a background job captures under its own key, apart from the start call's result",
       %{session: session} = ctx do
    metadata = JobSessionStub.metadata(ctx.session)
    capture_key = {:delivery, "checkpoint", "call-background"}

    assert {:ok, _message} =
             shell_callback(ctx, metadata, capture_key).(%{
               "command" => "make build",
               "background" => true
             })

    [%Record{id: id}] = Session.jobs(ctx.session)
    assert_receive {:job_settled, ^session, ^id}
    assert {:ok, %Record{output_ref: reference}} = Session.job(ctx.session, id)
    assert %MingaAgent.Tool.Output.Reference{} = reference

    assert {:ok, stored} =
             ArtifactStore.lookup_delivery(ctx.store, {:delivery, "checkpoint", "job:" <> id})

    assert stored.reference == reference
    assert {:error, :unknown_delivery} = ArtifactStore.lookup_delivery(ctx.store, capture_key)
  end

  test "a service call is checked before anything runs", ctx do
    shell = shell_callback(ctx, JobSessionStub.metadata(ctx.session))

    assert {:error, message} = shell.(%{"command" => "x", "name" => "-bad name"})
    assert message =~ "Invalid service name"

    assert {:error, message} = shell.(%{"command" => "x", "ready" => %{"port" => 4000}})
    assert message =~ "pass name as well"

    assert {:error, message} =
             shell.(%{"command" => "x", "name" => "web", "ready" => %{"pattern" => "("}})

    assert message =~ "not a valid regex"

    assert {:error, message} =
             shell.(%{"command" => "x", "name" => "web", "ready" => %{"port" => 70_000}})

    assert message =~ "ready.port"
    assert backend_runs(ctx) == []
    assert Session.jobs(ctx.session) == []
  end

  test "a hidden port is refused only when the selected sandbox can confine the service", ctx do
    id = make_ref()
    metadata = JobSessionStub.metadata(ctx.session, %{command_backend: FakeCommand.backend(id)})
    shell = tool_callback(ctx, "shell", metadata, nil, SystemProcessBackend)

    assert {:error, message} =
             shell.(%{"command" => "serve", "name" => "web", "ready" => %{"port" => 4000}})

    assert message =~ "ready.port cannot be observed"
    assert Session.jobs(ctx.session) == []
    refute_received {:fake_command, ^id, :started, _info}

    fallback = Map.put(metadata, :sandbox_backend, UnavailableSandboxBackend)
    shell = tool_callback(ctx, "shell", fallback, nil, SystemProcessBackend)

    starting =
      Task.async(fn ->
        shell.(%{"command" => "serve", "name" => "web", "ready" => %{"port" => 4000}})
      end)

    assert_receive {:fake_command, ^id, :started, %{pid: pid}}
    FakeCommand.emit(pid, id, {:exit_status, 0})
    Task.await(starting, wait_timeout())
  end

  # The command is a fake that the test drives; the real shell tool, job tools, Session stub and JobOwner run.
  test "a service runs until stopped, reports readiness, and can be read and written while it runs",
       ctx do
    id = make_ref()
    metadata = JobSessionStub.metadata(ctx.session, %{command_backend: FakeCommand.backend(id)})
    shell = tool_callback(ctx, "shell", metadata, nil, SystemProcessBackend)

    starting =
      Task.async(fn ->
        shell.(%{"command" => "serve", "name" => "web", "ready" => %{"pattern" => "ready-\\w+"}})
      end)

    assert_receive {:fake_command, ^id, :started, %{pid: pid}}
    assert_receive {:fake_command, ^id, :waiting}
    FakeCommand.emit(pid, id, {:data, "ready-now\n"})

    assert {:ok, started} = Task.await(starting, wait_timeout())
    assert [%Record{id: job_id, name: "web", timeout_secs: :infinity}] = Session.jobs(ctx.session)
    assert started =~ "Service web started as #{job_id}: running and ready."

    assert {:ok, status} = tool_callback(ctx, "job_status", metadata).(%{"job_id" => job_id})
    assert status =~ "Service: web"
    assert status =~ "Status: running, ready"
    assert status =~ "Input: open"

    assert {:ok, written} =
             tool_callback(ctx, "job_input", metadata).(%{"job_id" => job_id, "input" => "hi\n"})

    assert written =~ "Wrote 3 bytes"
    assert_received {:fake_command, ^id, :input, "hi\n", false}

    FakeCommand.emit(pid, id, {:data, "got:hi\n"})
    assert_receive {:fake_command, ^id, :waiting}

    assert {:ok, live} = tool_callback(ctx, "job_output", metadata).(%{"job_id" => job_id})
    assert live =~ "got:hi"
    assert live =~ "still running; output so far"

    assert {:ok, _stopped} = tool_callback(ctx, "job_cancel", metadata).(%{"job_id" => job_id})
    assert_receive {:job_settled, _stub, ^job_id}

    assert {:error, message} =
             tool_callback(ctx, "job_input", metadata).(%{"job_id" => job_id, "input" => "late"})

    assert message =~ "already finished"
  end

  test "without an owning session the shell refuses instead of running the command", ctx do
    no_session = %{parent_session: self()}

    for metadata <- [%{}, no_session], background? <- [false, true] do
      shell = shell_callback(ctx, metadata)
      assert {:error, message} = shell.(%{"command" => "make test", "background" => background?})
      assert message =~ "no owning agent session"
    end

    assert backend_runs(ctx) == []
    refute_received {:"$gen_call", _from, _request}
  end

  defp backend_runs(ctx) do
    case File.read(Path.join(ctx.root, "backend-runs")) do
      {:ok, runs} -> String.split(runs, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp shell_callback(ctx, metadata, capture_key \\ nil),
    do: tool_callback(ctx, "shell", metadata, capture_key)

  defp tool_callback(ctx, name, metadata, capture_key \\ nil, backend \\ ProbeBackend) do
    context =
      Context.new(
        project_root: ctx.root,
        artifact_store: ctx.store,
        capture_key:
          capture_key || {:delivery, "checkpoint", "call-#{System.unique_integer([:positive])}"},
        metadata:
          metadata
          |> Map.put(:process_backend, backend)
          |> Map.put(:sandbox_resolver_opts,
            options_server: ctx.options,
            enabled: true,
            backend: Map.get(metadata, :sandbox_backend, PassthroughSandboxBackend),
            fail_if_unavailable: false
          )
      )

    spec = Enum.find(Tools.all(), &(&1.name == name))
    MingaAgent.Tool.Spec.build_callback(spec, context)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
