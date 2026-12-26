defmodule MingaAgent.SessionScratchLifecycleTest do
  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.WorkingFolder

  @moduletag :tmp_dir

  test "saved scratch chat that completed a turn without touching files reopens writable from Home and another project",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    session_id = "session-brainstorm-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "Brainstorm CLI commands")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert File.ls!(scratch_dir) == []

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)
    assert File.ls!(scratch_dir) == []
    assert [{:conversation, %{id: ^session_id}}] = SessionStore.list_recoverable(store_dir)

    # Reopen from another project while scratch_dir is still empty, then close without writing.
    other_project = Path.join(dir, "other-project")
    File.mkdir_p!(Path.join(other_project, ".git"))
    {:ok, canon_other} = Minga.Project.Root.canonical_path(other_project)

    other_session =
      start_native_scratch_session(dir, store_dir,
        provider_opts: [working_folder: {:project, canon_other}, project_root: canon_other]
      )

    assert :ok = Session.load_session(other_session, session_id)
    assert :ok = Session.subscribe(other_session)
    assert Session.working_folder(other_session) == scratch
    refute WorkingFolder.read_only?(Session.working_folder(other_session))
    assert :ok = Session.send_prompt(other_session, "Follow up from another project")
    assert_receive {:agent_event, ^other_session, {:status_changed, :idle}}

    assert :ok = GenServer.stop(other_session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)
    assert File.ls!(scratch_dir) == []

    # Reopen from Home (no project open) and accept a follow-up that writes into the scratch directory.
    calls = :atomics.new(1, [])

    home_client = fn _model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        case :atomics.add_get(calls, 1, 1) do
          1 ->
            Minga.Test.SessionCase.build_stream_response(
              [
                ReqLLM.StreamChunk.tool_call(
                  "write_file",
                  %{
                    "path" => "followup.txt",
                    "mode" => "create",
                    "content" => "written after reopen\n",
                    "expected_revision" => "absent"
                  },
                  %{id: "call-write-followup"}
                ),
                ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
              ],
              %{input_tokens: 10, output_tokens: 5, total_cost: 0.001}
            )

          _ ->
            Minga.Test.SessionCase.build_stream_response(
              [
                ReqLLM.StreamChunk.text("Wrote followup.txt."),
                ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
              ],
              %{input_tokens: 10, output_tokens: 5, total_cost: 0.001}
            )
        end
      end
    end

    home_session =
      start_native_scratch_session(dir, store_dir,
        provider_opts: [working_folder: {:unavailable, :none}, llm_client: home_client]
      )

    assert :ok = Session.load_session(home_session, session_id)
    assert :ok = Session.subscribe(home_session)
    assert Session.working_folder(home_session) == scratch
    refute WorkingFolder.read_only?(Session.working_folder(home_session))

    assert :ok = Session.send_prompt(home_session, "Write followup.txt in scratch")
    assert_receive {:agent_event, ^home_session, {:status_changed, :idle}}
    assert File.read!(Path.join(scratch_dir, "followup.txt")) == "written after reopen\n"

    assert :ok = GenServer.stop(home_session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)
  end

  test "loading a saved scratch conversation cleans up the replaced unused scratch directory",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    saved_id = "session-saved-target-#{System.unique_integer([:positive])}"
    unused_id = "session-unused-source-#{System.unique_integer([:positive])}"
    {:scratch, saved_dir} = saved_scratch = WorkingFolder.scratch(saved_id)
    {:scratch, unused_dir} = unused_scratch = WorkingFolder.scratch(unused_id)
    on_exit(fn -> File.rm_rf(saved_dir) end)
    on_exit(fn -> File.rm_rf(unused_dir) end)

    saved =
      start_native_scratch_session(dir, store_dir,
        session_id: saved_id,
        provider_opts: [working_folder: saved_scratch, project_root: saved_dir]
      )

    assert :ok = Session.subscribe(saved)
    assert :ok = Session.send_prompt(saved, "Brainstorm before switching")
    assert_receive {:agent_event, ^saved, {:status_changed, :idle}}
    assert :ok = GenServer.stop(saved, :normal, Call.timeout())

    unused =
      start_native_scratch_session(dir, store_dir,
        session_id: unused_id,
        provider_opts: [working_folder: unused_scratch, project_root: unused_dir]
      )

    assert File.dir?(unused_dir)
    assert :ok = Session.load_session(unused, saved_id)
    refute File.exists?(unused_dir)
    assert Session.working_folder(unused) == saved_scratch

    assert :ok = GenServer.stop(unused, :normal, Call.timeout())
    assert File.dir?(saved_dir)
  end

  test "loading a saved scratch conversation completes and retains the replaced scratch directory when the store contains an invalid-shape JSON record",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    saved_id = "session-saved-shape-#{System.unique_integer([:positive])}"
    unused_id = "session-unused-shape-#{System.unique_integer([:positive])}"
    {:scratch, saved_dir} = saved_scratch = WorkingFolder.scratch(saved_id)
    {:scratch, unused_dir} = unused_scratch = WorkingFolder.scratch(unused_id)
    on_exit(fn -> File.rm_rf(saved_dir) end)
    on_exit(fn -> File.rm_rf(unused_dir) end)

    saved =
      start_native_scratch_session(dir, store_dir,
        session_id: saved_id,
        provider_opts: [working_folder: saved_scratch, project_root: saved_dir]
      )

    assert :ok = Session.subscribe(saved)
    assert :ok = Session.send_prompt(saved, "Saved before invalid shape")
    assert_receive {:agent_event, ^saved, {:status_changed, :idle}}
    assert :ok = GenServer.stop(saved, :normal, Call.timeout())

    bad_path = Path.join(SessionStore.sessions_dir(store_dir), "bad-shape.json")

    File.write!(
      bad_path,
      JSON.encode!(%{"id" => "bad-shape", "version" => 6, "messages" => 123})
    )

    unused =
      start_native_scratch_session(dir, store_dir,
        session_id: unused_id,
        provider_opts: [working_folder: unused_scratch, project_root: unused_dir]
      )

    assert :ok = Session.load_session(unused, saved_id)
    assert Session.working_folder(unused) == saved_scratch
    assert File.dir?(unused_dir)

    assert :ok = GenServer.stop(unused, :normal, Call.timeout())
    assert File.dir?(saved_dir)
  end

  test "closing after clearing history keeps a scratch directory backed by the prior saved chat",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    session_id = "session-clear-keeps-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "First brainstorm")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    assert :ok = Session.new_session(session)
    refute Session.session_id(session) == session_id

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)
  end

  test "closing after a saved conversation between two resets keeps its scratch directory and reopens writable",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    initial_id = "session-reset-init-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(initial_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: initial_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    assert :ok = Session.subscribe(session)

    # First reset creates an intermediate conversation ID that completes a turn without touching files.
    assert :ok = Session.new_session(session)
    intermediate_id = Session.session_id(session)
    refute intermediate_id == initial_id

    assert :ok = Session.send_prompt(session, "Intermediate brainstorm")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert File.ls!(scratch_dir) == []

    # Second reset leaves an unused conversation whose ID matches neither basename nor intermediate_id.
    assert :ok = Session.new_session(session)
    final_id = Session.session_id(session)
    refute final_id == intermediate_id

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)
    assert [{:conversation, %{id: ^intermediate_id}}] = SessionStore.list_recoverable(store_dir)

    # Reopen the intermediate conversation from Home and verify it stays writable and accepts a follow-up.
    reopened =
      start_native_scratch_session(dir, store_dir,
        provider_opts: [working_folder: {:unavailable, :none}]
      )

    assert :ok = Session.load_session(reopened, intermediate_id)
    assert :ok = Session.subscribe(reopened)
    assert Session.working_folder(reopened) == scratch
    refute WorkingFolder.read_only?(Session.working_folder(reopened))
    assert :ok = Session.send_prompt(reopened, "Follow up after reopening")
    assert_receive {:agent_event, ^reopened, {:status_changed, :idle}}
  end

  test "retains an empty scratch directory when the session store lookup fails or is inconclusive",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    session_id = "session-inconclusive-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "Saved turn before store outage")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert File.ls!(scratch_dir) == []

    sessions_dir = SessionStore.sessions_dir(store_dir)
    corrupt_path = Path.join(sessions_dir, "unreadable-record.json")
    File.write!(corrupt_path, "{broken json")

    # Even if the session's own record were temporarily unreadable alongside an inconclusive store error,
    # termination cleanup preserves the empty scratch directory.
    File.rename!(
      Path.join(sessions_dir, "#{session_id}.json"),
      Path.join(sessions_dir, "#{session_id}.json.bak")
    )

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    assert File.dir?(scratch_dir)

    # Restore the saved record and verify it reopens writable.
    File.rm!(corrupt_path)

    File.rename!(
      Path.join(sessions_dir, "#{session_id}.json.bak"),
      Path.join(sessions_dir, "#{session_id}.json")
    )

    reopened =
      start_native_scratch_session(dir, store_dir,
        provider_opts: [working_folder: {:unavailable, :none}]
      )

    assert :ok = Session.load_session(reopened, session_id)
    assert Session.working_folder(reopened) == scratch
    refute WorkingFolder.read_only?(Session.working_folder(reopened))
  end

  test "closing an unused persistent scratch session removes its empty directory even after a notice save",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    session_id = "session-unused-notice-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    Session.add_system_message(session, "Minga is working in a scratch folder.", :info)
    :sys.get_state(session)
    send(session, :save_session)
    :sys.get_state(session)

    assert [] == SessionStore.list_recoverable(store_dir)

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    refute File.exists?(scratch_dir)
  end

  test "closing a scratch session with files keeps its nonempty directory", %{tmp_dir: dir} do
    store_dir = Path.join(dir, "store")
    session_id = "session-nonempty-close-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    proto_file = Path.join(scratch_dir, "proto.txt")
    File.write!(proto_file, "keep me")

    session =
      start_native_scratch_session(dir, store_dir,
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    assert :ok = GenServer.stop(session, :normal, Call.timeout())
    assert File.read!(proto_file) == "keep me"
  end

  defp start_native_scratch_session(dir, store_dir, opts) do
    if LLMDB.epoch() == 0, do: assert([_ | _] = LLMDB.models())

    model = "openai:gpt-6.1-sol"

    resolver_opts =
      ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
      |> Keyword.delete(:credential_snapshot)

    credential_opts = ModelSelectionFixture.oauth_fixture_opts(dir)
    {extra_provider_opts, session_opts} = Keyword.pop(opts, :provider_opts, [])

    default_client = fn _model, messages, options ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
        Minga.Test.SessionCase.build_stream_response(
          [
            ReqLLM.StreamChunk.text("Brainstorming reply."),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ],
          %{input_tokens: 10, output_tokens: 5, total_cost: 0.001}
        )
      end
    end

    provider_opts =
      [
        model: model,
        model_resolver_opts: resolver_opts,
        credential_opts: credential_opts,
        config: %MingaAgent.Config{tool_approval: :none},
        llm_client: default_client,
        max_retries: 0
      ]
      |> Keyword.merge(extra_provider_opts)

    base_opts = [
      provider: Native,
      persist?: true,
      session_store_dir: store_dir,
      artifact_runtime: MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime(),
      hooks_enabled?: false,
      tool_approval_policy: :none,
      model_name: model,
      credentials_snapshot_fn: fn -> MingaAgent.Credentials.snapshot(credential_opts) end
    ]

    session =
      start_supervised!(
        {Session,
         Keyword.merge(base_opts, session_opts) |> Keyword.put(:provider_opts, provider_opts)},
        id: {:session, System.unique_integer([:positive])}
      )

    :sys.get_state(session)
    session
  end
end
