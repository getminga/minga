defmodule MingaAgent.Tools.RetainedShellToolTest do
  # The canonical shell callback saves dirty buffers through the global Buffer.Registry.
  use ExUnit.Case, async: false

  alias Minga.Test.FakeCommand
  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools
  alias MingaAgent.Tools.FetchOutput

  # The shell, job and fetch tools on their production path, with a fake producer the test drives.

  test "job_output hands back the job's retained reference in the shape fetch_output accepts" do
    root = Minga.Test.TempDir.create!()
    store = start_store(root)

    session =
      start_supervised!({MingaAgent.Test.JobSessionStub, observer: self()}, id: make_ref())

    bytes = String.duplicate("job output line\n", 5_000)
    id = make_ref()
    backend = FakeCommand.backend(id)

    foreground = job_context(root, store, session, backend, "foreground-job")
    running = Task.async(fn -> tool(foreground, "shell").(%{"command" => "cat job-output"}) end)
    produce(id, bytes)

    assert {:ok, %Output{} = output} = Task.await(running, wait_timeout())
    assert [%Record{id: fg_id, output_ref: fg_ref}] = MingaAgent.Session.jobs(session)
    assert fg_ref == output.reference
    assert fetch_all(foreground, job_output_reference(foreground, fg_id)) == bytes

    background = job_context(root, store, session, backend, "background-job")

    assert {:ok, _handle} =
             tool(background, "shell").(%{"command" => "cat job-output", "background" => true})

    produce(id, bytes)
    assert_receive {:job_settled, ^session, "job-2"}

    assert {:ok, %Record{status: {:terminal, :completed, 0}, output_ref: %Reference{}}} =
             MingaAgent.Session.job(session, "job-2")

    assert fetch_all(background, job_output_reference(background, "job-2")) == bytes
  end

  # Delivers the output in reader-sized chunks, then a successful exit.
  defp produce(id, bytes) do
    assert_receive {:fake_command, ^id, :started, %{pid: pid}}

    for chunk <- chunks(bytes, 65_536), do: FakeCommand.emit(pid, id, {:data, chunk})
    FakeCommand.emit(pid, id, {:exit_status, 0})
  end

  defp chunks(bytes, size) when byte_size(bytes) <= size, do: [bytes]

  defp chunks(bytes, size) do
    <<chunk::binary-size(^size), rest::binary>> = bytes
    [chunk | chunks(rest, size)]
  end

  defp job_context(root, store, session, backend, id) do
    Context.new(
      project_root: root,
      artifact_store: store,
      capture_key: {:delivery, "checkpoint", id},
      metadata: MingaAgent.Test.JobSessionStub.metadata(session, %{command_backend: backend})
    )
  end

  defp tool(context, name),
    do: Spec.build_callback(Enum.find(Tools.all(), &(&1.name == name)), context)

  # Reads the reference the model would copy out of job_output, as fetch_output decodes it.
  defp job_output_reference(context, job_id) do
    assert {:ok, text} = tool(context, "job_output").(%{"job_id" => job_id})

    [_before, rest] = String.split(text, "Full output reference for fetch_output: ", parts: 2)
    [json | _preview] = String.split(rest, "\n", parts: 2)
    encoded = JSON.decode!(json)

    {:ok, reference} =
      Reference.new(
        token: encoded["token"],
        media_type: encoded["media_type"],
        bytes: encoded["bytes"],
        items: encoded["items"],
        sha256: encoded["sha256"]
      )

    reference
  end

  defp start_store(root) do
    quota =
      start_supervised!(
        Supervisor.child_spec({ArtifactQuota, root: root},
          id: {:quota, make_ref()},
          restart: :temporary
        )
      )

    start_supervised!(
      Supervisor.child_spec(
        {ArtifactStore, root: root, quota: quota, session_id: "retained-shell"},
        id: {:store, make_ref()},
        restart: :temporary
      )
    )
  end

  defp fetch_all(ctx, reference) do
    Enum.map_join(Enum.to_list(0..(reference.bytes - 1)//51_200), fn start ->
      assert {:ok, output} =
               FetchOutput.execute(ctx, %{
                 "reference" =>
                   Map.new(Map.from_struct(reference), fn {key, value} ->
                     {Atom.to_string(key), value}
                   end),
                 "unit" => "bytes",
                 "start" => start,
                 "count" => min(51_200, reference.bytes - start)
               })

      output.view
    end)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
