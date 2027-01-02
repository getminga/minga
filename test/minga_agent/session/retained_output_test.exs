defmodule MingaAgent.Session.RetainedOutputTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.{ArtifactStore, ArtifactStores, ArtifactSupervisor, ToolCall, TurnUsage}
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range

  test "a reopened session reads the original tool range without confusing a different result" do
    dir = Minga.Test.TempDir.create!()
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "Supervisor#{suffix}"),
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}")
    ]

    start_supervised!({ArtifactSupervisor, opts})
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    record = "retained-output-session"
    {:ok, store} = ArtifactStores.ensure_record(record, runtime)
    capture_status = {:incomplete, :interrupted}
    bytes = "discarded heading\noriginal λ界\t  \n"
    expected = "original λ界\t  \n"

    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "retained-test", "original"}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    {:ok, _progress} = ArtifactStore.append(store, capture, bytes)
    {:ok, %{reference: reference}} = ArtifactStore.finish(store, capture, capture_status)
    {:ok, prefix} = Range.new(:captured_prefix, :bytes, 0, byte_size(bytes), :unknown)

    {:ok, output} =
      Output.new("short preview", capture_status, prefix,
        reference: reference,
        presentation: {:truncated, :unknown}
      )

    tool = ToolCall.new("original", "shell", %{}) |> ToolCall.complete(output.view, output)

    :ok =
      SessionStore.save(
        %{
          id: record,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:tool_call, tool}, {:assistant, "not a tool"}],
          message_ids: [17, 18],
          continuation: Continuation.new(),
          usage: TurnUsage.new()
        },
        dir,
        artifact_runtime: runtime
      )

    :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)

    session =
      start_test_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record)
    %{connection: %{target: first_target}} = Session.editor_snapshot(session)
    assert :ok = Session.load_session(session, record)
    %{connection: %{target: target}} = Session.editor_snapshot(session)
    assert target.session == first_target.session
    assert target.session_id == first_target.session_id
    assert target.epoch != first_target.epoch
    {:ok, range} = Range.new(:requested, :bytes, 18, byte_size(expected), byte_size(bytes))

    assert {:error, :stale_target} =
             Session.read_retained_output(first_target, 17, reference, range)

    assert {:ok, %{bytes: ^expected, capture: ^capture_status, selection: ^range}} =
             Session.read_retained_output(target, 17, reference, range)

    assert {:error, :output_unavailable} =
             Session.read_retained_output(target, 18, reference, range)

    assert {:error, :output_changed} =
             Session.read_retained_output(
               target,
               17,
               %{reference | sha256: String.duplicate("0", 64)},
               range
             )

    assert {:error, :stale_target} =
             Session.read_retained_output(
               %{target | session_id: "other-record"},
               17,
               reference,
               range
             )

    assert {:error, :invalid_range} =
             Session.read_retained_output(target, 17, reference, %{range | start: nil})

    assert {:ok, %{bytes: ^expected}} =
             Session.read_retained_output(target, 17, reference, range)

    {:ok, reopened_store} = ArtifactStores.ensure_record(record, runtime)
    :ok = ArtifactStore.reconcile_snapshot_pins(reopened_store, nil)
    assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(reopened_store)

    assert {:error, :expired} =
             Session.read_retained_output(target, 17, reference, range)
  end

  @tag :tmp_dir
  test "delete_conversation stops Session after unlink even when an open capture returns :record_in_use",
       %{tmp_dir: dir} do
    runtime = MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime()
    record = "delete-open-capture"

    :ok =
      SessionStore.save(
        %{
          id: record,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:user, "hello"}],
          continuation: Continuation.new(),
          usage: TurnUsage.new()
        },
        dir,
        artifact_runtime: runtime
      )

    session =
      start_test_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: true
      )

    assert :ok = Session.load_session(session, record)
    %{connection: %{target: target}} = Session.editor_snapshot(session)

    {:ok, store} = ArtifactStores.ensure_record(record, runtime)

    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "delete-open-capture", "tool-1"}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    {:ok, _progress} = ArtifactStore.append(store, capture, "streaming tool bytes")

    ref = Process.monitor(session)
    assert :ok = Session.delete_conversation(target)
    assert_receive {:DOWN, ^ref, :process, ^session, {:shutdown, :conversation_deleted}}

    path = Path.join(SessionStore.sessions_dir(dir), "#{record}.json")
    refute File.exists?(path)

    # Once the open capture finishes, artifact cleanup drops the retained record cleanly.
    {:ok, _stored} = ArtifactStore.finish(store, capture, :complete)
    assert :ok = SessionStore.delete_artifacts(record, artifact_runtime: runtime)
    assert %{namespaces: 0, artifacts: 0} = MingaAgent.ArtifactQuota.usage(runtime.quota)
  end

  test "reads retained bytes for a job record and a checklist item and enforces identity" do
    dir = Minga.Test.TempDir.create!()
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "JobChecklistSup#{suffix}"),
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "JobChecklistQuota#{suffix}"),
      registry: Module.concat(__MODULE__, "JobChecklistReg#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "JobChecklistStores#{suffix}")
    ]

    start_supervised!({ArtifactSupervisor, opts})
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    record = "job-checklist-retained"
    {:ok, store} = ArtifactStores.ensure_record(record, runtime)
    bytes = "retained job and checklist bytes\n"

    {:ok, spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "job-checklist", "j1"}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    {:ok, _progress} = ArtifactStore.append(store, capture, bytes)
    {:ok, %{reference: reference}} = ArtifactStore.finish(store, capture, :complete)

    now = DateTime.utc_now()

    {:ok, job, ledger} =
      MingaAgent.Session.JobLedger.admit(
        MingaAgent.Session.JobLedger.new(),
        %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
        2,
        now
      )

    ledger =
      MingaAgent.Session.JobLedger.settle(
        ledger,
        job.id,
        job.epoch,
        :failed,
        1,
        %{reference: reference, preview: "failed"},
        now
      )

    {:ok, checklist} =
      MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, [
        %{
          "id" => "item-1",
          "description" => "Verify tests",
          "status" => "done",
          "result_ref" => reference
        }
      ])

    :ok =
      SessionStore.save(
        %{
          id: record,
          timestamp: DateTime.to_iso8601(now),
          model_name: "test-model",
          messages: [{:user, "run checks"}],
          continuation: Continuation.new(),
          usage: TurnUsage.new(),
          checklist: checklist,
          job_ledger: ledger
        },
        dir,
        artifact_runtime: runtime
      )

    session =
      start_test_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record)
    %{connection: %{target: target}} = Session.editor_snapshot(session)
    {:ok, range} = Range.new(:requested, :bytes, 0, byte_size(bytes), byte_size(bytes))

    assert {:ok, %{bytes: ^bytes, capture: :complete, selection: ^range}} =
             Session.read_job_output(session, record, job.id, job.epoch, reference, range)

    assert {:error, :stale_target} =
             Session.read_job_output(session, "other", job.id, job.epoch, reference, range)

    assert {:error, :output_changed} =
             Session.read_job_output(
               session,
               record,
               job.id,
               job.epoch,
               %{reference | bytes: 1},
               range
             )

    assert {:ok, %{bytes: ^bytes, capture: :complete, selection: ^range}} =
             Session.read_checklist_output(target, "item-1", reference, range)

    assert {:error, :stale_target} =
             Session.read_checklist_output(
               %{target | session_id: "other"},
               "item-1",
               reference,
               range
             )

    assert {:error, :output_changed} =
             Session.read_checklist_output(target, "item-1", %{reference | bytes: 1}, range)
  end
end
