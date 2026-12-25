defmodule MingaEditor.Agent.ProjectMoveTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolApproval
  alias MingaAgent.Tools
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @moduletag :tmp_dir

  defp make_state(tmp_dir) do
    base = TestHelpers.base_state(rendering: :disabled)
    config_file = Path.join(tmp_dir, "known-projects")

    project_server =
      start_supervised!(
        {Project, name: nil, known_projects_file: config_file},
        id: {:project, System.unique_integer([:positive])}
      )

    %{base | interaction: %{base.interaction | project_server: project_server}}
  end

  defp start_session(opts) do
    base_opts = [
      provider: Native,
      persist?: false,
      model_name: "anthropic/claude-sonnet-4",
      credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end
    ]

    start_supervised!(
      {Session, Keyword.merge(base_opts, opts)},
      id: {:session, System.unique_integer([:positive])}
    )
  end

  defp start_native_scratch_session(dir, store_dir, opts) do
    if LLMDB.epoch() == 0, do: assert([_ | _] = LLMDB.models())

    model = "openai:gpt-6.1-sol"

    resolver_opts =
      MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
      |> Keyword.delete(:credential_snapshot)

    credential_opts = fixture_credential_opts(dir)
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

  defp fixture_credential_opts(dir) do
    credentials_dir = Path.join(dir, "credentials")
    oauth_path = Path.join(credentials_dir, "oauth.json")

    unless File.exists?(oauth_path) do
      File.mkdir_p!(credentials_dir)

      oauth_payload =
        MingaAgent.OAuth.oauth_file_payload(%{
          access: "fixture-access",
          refresh: "fixture-refresh",
          expires: System.system_time(:millisecond) + 3_600_000,
          account_id: "fixture-account"
        })

      File.write!(oauth_path, JSON.encode!(oauth_payload))
      File.chmod!(oauth_path, 0o600)
    end

    env =
      Map.new(MingaAgent.Credentials.known_providers(), fn provider ->
        {MingaAgent.Credentials.env_var_for(provider), nil}
      end)

    [config_dir: credentials_dir, env: env, oauth_path: oauth_path]
  end

  defp stop_and_wait(session) do
    ref = Process.monitor(session)
    GenServer.stop(session, :normal)
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}
  end

  defp attach_session(state, session_id, session_pid) do
    entry =
      Conversation.new(session_id, state.workspace.agent_ui)
      |> Conversation.attach(session_pid)

    state
    |> Conversations.open(entry)
    |> Conversations.open_in_split(session_id)
  end

  defp await_event(state) do
    assert_receive {:project_move_event, event}
    ProjectMove.receive_event(state, event)
  end

  describe "create_project/2 and :project_new" do
    test "creates a new directory, initializes git, registers it, and activates it", %{
      tmp_dir: dir
    } do
      state = make_state(dir)

      # Outside ExUnit's tmp/<ModuleTest>/ path, which Project skips when persisting known_projects.
      outside =
        Path.join(System.tmp_dir!(), "minga-new-proj-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      new_path = Path.join(outside, "my-new-app")

      assert {:ok, canonical, true, updated} = ProjectMove.create_project(state, new_path)
      assert File.dir?(canonical)
      assert File.dir?(Path.join(canonical, ".git"))
      assert canonical in Project.known_projects(state.interaction.project_server)
      assert Project.root(state.interaction.project_server) == canonical
      assert updated.workspace.file_tree.project_root == canonical
    end

    test ":project_new opens NewProject modal and creates the project asynchronously", %{
      tmp_dir: dir
    } do
      state = make_state(dir)
      opened = ProjectCommands.execute(state, :project_new)

      assert {:new_project, %MingaEditor.State.ModalOverlay.NewProject{}} =
               opened.shell_runtime.state.modal

      new_path = Path.join(dir, "prompt-app")

      done =
        opened
        |> MingaEditor.Commands.Launchpad.new_project_modal_change(new_path)
        |> MingaEditor.Commands.Launchpad.new_project_modal_submit()
        |> await_event()

      assert File.dir?(Path.join(new_path, ".git"))
      assert done.shell_runtime.state.notice.message =~ "Created project:"
    end

    test "refuses ~, /, relative paths, and existing files", %{tmp_dir: dir} do
      state = make_state(dir)
      file = Path.join(dir, "not-a-dir")
      File.write!(file, "x")

      assert {:error, {:too_broad, _}} = ProjectMove.create_project(state, "~")
      assert {:error, {:too_broad, "/"}} = ProjectMove.create_project(state, "/")
      assert {:error, :invalid_path} = ProjectMove.create_project(state, "relative/app")
      assert {:error, {:not_a_directory, _}} = ProjectMove.create_project(state, file)
    end
  end

  describe "Session.change_working_folder/2 and scratch cleanup" do
    test "moves empty scratch to a new project in place, keeps history, appends one notice, and deletes empty scratch",
         %{tmp_dir: dir} do
      session_id = "session-move-empty-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [
            working_folder: scratch,
            project_root: scratch_dir
          ]
        )

      Session.add_system_message(session, "Earlier brainstorming note")
      before_messages = Session.messages(session)
      assert Enum.any?(before_messages, &match?({:system, "Earlier brainstorming note", _}, &1))

      state = attach_session(make_state(dir), session_id, session)
      target = Path.join(dir, "brand-new-project")

      updated =
        state
        |> ProjectMove.submit_target(target)
        |> await_event()
        |> await_event()

      {:ok, canonical_target} = Minga.Project.Root.canonical_path(target)

      assert Session.working_folder(session) == {:project, canonical_target}
      refute File.exists?(scratch_dir)
      assert File.dir?(Path.join(canonical_target, ".git"))
      assert Project.root(state.interaction.project_server) == canonical_target
      assert updated.workspace.file_tree.project_root == canonical_target

      after_messages = Session.messages(session)
      assert length(after_messages) == length(before_messages) + 1
      assert Enum.any?(after_messages, &match?({:system, "Earlier brainstorming note", _}, &1))

      assert Enum.any?(after_messages, fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)
    end

    test "moves project A to project B preserving conversation history", %{tmp_dir: dir} do
      proj_a = Path.join(dir, "proj-a")
      proj_b = Path.join(dir, "proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      session_id = "session-a-to-b-#{System.unique_integer([:positive])}"

      session =
        start_session(
          session_id: session_id,
          provider_opts: [
            working_folder: {:project, canon_a},
            project_root: canon_a
          ]
        )

      Session.add_system_message(session, "Note from project A")
      assert :ok = Session.change_working_folder(session, {:project, canon_b})
      assert Session.working_folder(session) == {:project, canon_b}

      messages = Session.messages(session)
      assert Enum.any?(messages, &match?({:system, "Note from project A", _}, &1))

      assert Enum.any?(messages, fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)
    end

    test "non-empty scratch prompts y/n, moves files on y, and keeps scratch files on n", %{
      tmp_dir: dir
    } do
      session_id = "session-nonempty-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state = attach_session(make_state(dir), session_id, session)
      target = Path.join(dir, "dest-yes")

      prompted = state |> ProjectMove.submit_target(target) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               prompted.shell_runtime.state.modal

      moved = MoveToProjectConfirm.on_submit("y", prompted, context) |> await_event()
      assert File.exists?(Path.join(target, "proto.ex"))
      refute File.exists?(scratch_dir)
      assert moved.shell_runtime.state.notice.message =~ "moved chat and scratch files"

      # Now test answering "n" keeps scratch files.
      session_id_no = "session-nonempty-no-#{System.unique_integer([:positive])}"
      {:scratch, scratch_no} = scratch_folder_no = WorkingFolder.scratch(session_id_no)
      on_exit(fn -> File.rm_rf(scratch_no) end)
      File.write!(Path.join(scratch_no, "keep.txt"), "stay")

      session_no =
        start_session(
          session_id: session_id_no,
          provider_opts: [working_folder: scratch_folder_no, project_root: scratch_no]
        )

      state_no = attach_session(make_state(dir), session_id_no, session_no)
      target_no = Path.join(dir, "dest-no")

      prompted_no = state_no |> ProjectMove.submit_target(target_no) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context_no}}} =
               prompted_no.shell_runtime.state.modal

      _done_no = MoveToProjectConfirm.on_submit("n", prompted_no, context_no) |> await_event()
      refute File.exists?(Path.join(target_no, "keep.txt"))
      assert File.exists?(Path.join(scratch_no, "keep.txt"))
    end

    test "refuses scratch file move on filename collision and dangling symlink without overwriting",
         %{tmp_dir: dir} do
      session_id = "session-collision-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "README.md"), "from scratch")

      target = Path.join(dir, "existing-target")
      File.mkdir_p!(target)
      colliding = Path.join(target, "README.md")
      File.write!(colliding, "from target")

      assert {:error, {:collision, ^colliding}} =
               ProjectMove.move_scratch_files(scratch_dir, target)

      assert File.read!(colliding) == "from target"
      assert File.read!(Path.join(scratch_dir, "README.md")) == "from scratch"

      # Dangling symlink in target counts as a collision and is never overwritten.
      symlink_target = Path.join(dir, "dangling-target")
      File.mkdir_p!(symlink_target)
      dangling = Path.join(symlink_target, "README.md")
      File.ln_s!(Path.join(dir, "does-not-exist"), dangling)

      assert {:error, {:collision, ^dangling}} =
               ProjectMove.check_scratch_collisions(scratch_dir, symlink_target)

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling)
      assert File.read!(Path.join(scratch_dir, "README.md")) == "from scratch"

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state = attach_session(make_state(dir), session_id, session)
      result = state |> ProjectMove.submit_target(target) |> await_event()
      assert result.shell_runtime.state.notice.message =~ "README.md already exists"
    end

    test "leaves scratch files intact and does not announce success when Session refuses or fails to persist",
         %{tmp_dir: dir} do
      session_id = "session-rollback-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      proto = Path.join(scratch_dir, "keep-me.ex")
      File.write!(proto, "defmodule KeepMe do end")

      # Point session_store_dir at a plain file so persist_session_transition/1 fails deterministically.
      blocked_store = Path.join(dir, "blocked-store")
      File.write!(blocked_store, "not a directory")

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: blocked_store,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      target_dir = Path.join(dir, "rollback-dest")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      assert {:error, _reason} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

      assert Session.working_folder(session) == scratch
      assert File.exists?(proto)
      refute File.exists?(Path.join(canon_target, "keep-me.ex"))

      refute Enum.any?(Session.messages(session), fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)

      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}
    end

    test "stops an unused scratch session and deletes its empty scratch directory" do
      session_id = "session-cleanup-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      assert File.dir?(scratch_dir)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      ref = Process.monitor(session)
      GenServer.stop(session, :normal)
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
      refute File.exists?(scratch_dir)
    end

    test "reopening a saved scratch conversation from another project stays writable", %{
      tmp_dir: dir
    } do
      store_dir = Path.join(dir, "store")
      session_id = "session-saved-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      data = %{
        id: session_id,
        model_name: "anthropic/claude-sonnet-4",
        provider_name: "anthropic",
        working_folder: scratch,
        messages: [],
        usage: %MingaAgent.TurnUsage{},
        continuation: MingaAgent.Session.Continuation.new()
      }

      assert :ok = SessionStore.save(data, store_dir)

      other_project = Path.join(dir, "other-project")
      File.mkdir_p!(Path.join(other_project, ".git"))
      {:ok, canon_other} = Minga.Project.Root.canonical_path(other_project)

      session =
        start_session(
          session_store_dir: store_dir,
          provider_opts: [
            working_folder: {:project, canon_other},
            project_root: canon_other
          ]
        )

      assert :ok = Session.load_session(session, session_id)
      assert Session.working_folder(session) == scratch
      refute WorkingFolder.read_only?(Session.working_folder(session))
    end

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

      stop_and_wait(session)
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

      stop_and_wait(other_session)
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

      stop_and_wait(home_session)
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
      stop_and_wait(saved)

      unused =
        start_native_scratch_session(dir, store_dir,
          session_id: unused_id,
          provider_opts: [working_folder: unused_scratch, project_root: unused_dir]
        )

      assert File.dir?(unused_dir)
      assert :ok = Session.load_session(unused, saved_id)
      refute File.exists?(unused_dir)
      assert Session.working_folder(unused) == saved_scratch

      stop_and_wait(unused)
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
      stop_and_wait(saved)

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

      stop_and_wait(unused)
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

      stop_and_wait(session)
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

      stop_and_wait(session)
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

      stop_and_wait(session)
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

      stop_and_wait(session)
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

      stop_and_wait(session)
      assert File.read!(proto_file) == "keep me"
    end

    test "normalizes 3-tuple :exdev copy errors, keeps prior copies and scratch intact for recovery",
         %{tmp_dir: dir} do
      session_id = "session-exdev-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      file_b = Path.join(scratch_dir, "b.txt")
      File.write!(file_a, "alpha")
      File.write!(file_b, "beta")

      target = Path.join(dir, "exdev-target")
      File.mkdir_p!(target)
      target_a = Path.join(target, "a.txt")
      partial_b = Path.join(target, "b.txt")

      assert {:error,
              {:copied_files_remaining,
               {:file_move_failed, ^file_b, {:copy_failed, ^partial_b, :eio}}, [^target_a]}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 exdev_fn: fn _ -> true end,
                 cp_fn: fn src, dst ->
                   if Path.basename(src) == "b.txt" do
                     File.write!(dst, "partial")
                     {:error, :eio, dst}
                   else
                     File.cp_r(src, dst)
                   end
                 end
               )

      assert File.read!(file_a) == "alpha"
      assert File.read!(file_b) == "beta"
      assert File.read!(target_a) == "alpha"
      assert File.read!(partial_b) == "partial"

      formatted =
        ProjectMove.format_error(
          {:copied_files_remaining, {:file_move_failed, file_b, {:copy_failed, partial_b, :eio}},
           [target_a]}
        )

      assert formatted =~ Minga.Project.collapse_home(target_a)
    end

    test "keeps cross-volume originals recoverable without unlinking on :exdev move_scratch_files",
         %{tmp_dir: dir} do
      session_id = "session-exdev-recoverable-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      file_b = Path.join(scratch_dir, "b.txt")
      File.write!(file_a, "alpha")
      File.write!(file_b, "beta")

      target = Path.join(dir, "exdev-recoverable-target")
      File.mkdir_p!(target)
      target_a = Path.join(target, "a.txt")
      target_b = Path.join(target, "b.txt")
      parent = self()

      assert {:ok_with_warning,
              [
                {:source_retained_recoverable, ^file_a, ^target_a},
                {:source_retained_recoverable, ^file_b, ^target_b}
              ]} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 exdev_fn: fn _ -> true end,
                 rm_fn: fn path ->
                   send(parent, {:unexpected_rm, path})
                   File.rm_rf(path)
                 end
               )

      refute_received {:unexpected_rm, _}
      assert File.read!(target_a) == "alpha"
      assert File.read!(target_b) == "beta"
      assert File.read!(file_a) == "alpha"
      assert File.read!(file_b) == "beta"

      formatted = ProjectMove.format_error({:source_retained_recoverable, file_b, target_b})
      assert formatted =~ Minga.Project.collapse_home(target_b)
      assert formatted =~ Minga.Project.collapse_home(file_b)
    end

    test "refuses to overwrite new scratch entries during rollback and surfaces rollback_failed",
         %{tmp_dir: dir} do
      session_id = "session-rollback-collision-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      file_b = Path.join(scratch_dir, "b.txt")
      File.write!(file_a, "original-a")
      File.write!(file_b, "original-b")

      target = Path.join(dir, "rollback-collision-target")
      File.mkdir_p!(target)

      assert {:error,
              {:rollback_failed, {:file_move_failed, ^file_b, {:copy_failed, ^file_b, :eio}},
               [{:collision, ^file_a}]}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 exdev_fn: &(Path.basename(&1) == "b.txt"),
                 cp_fn: fn src, dst ->
                   if Path.basename(src) == "b.txt" do
                     File.write!(file_a, "new-in-scratch")
                     {:error, :eio, src}
                   else
                     File.cp_r(src, dst)
                   end
                 end
               )

      assert File.read!(file_a) == "new-in-scratch"
      assert File.read!(Path.join(target, "a.txt")) == "original-a"
      assert File.read!(file_b) == "original-b"
    end

    test "commits destination and keeps cross-volume originals recoverable with editor activation and warning",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "store")
      session_id = "session-exdev-post-commit-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      src_nested = Path.join(scratch_dir, "nested")
      File.mkdir_p!(src_nested)
      File.write!(file_a, "earlier")
      File.write!(Path.join(src_nested, "keep.txt"), "keep-me")

      outside =
        Path.join(
          System.tmp_dir!(),
          "minga-exdev-post-commit-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(outside) end)
      target = Path.join(outside, "exdev-post-commit-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      dst_a = Path.join(canon_target, "a.txt")
      dst_nested = Path.join(canon_target, "nested")

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "first turn before move")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      parent = self()

      assert {:ok_with_warning, ^canon_target, false, true,
              [
                {:source_retained_recoverable, ^file_a, ^dst_a},
                {:source_retained_recoverable, ^src_nested, ^dst_nested}
              ]} =
               result =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 exdev_fn: fn _ -> true end,
                 rm_fn: fn path ->
                   send(parent, {:unexpected_rm, path})
                   File.rm_rf(path)
                 end
               )

      refute_received {:unexpected_rm, _}
      assert Session.working_folder(session) == {:project, canon_target}
      assert File.read!(dst_a) == "earlier"
      assert File.read!(Path.join(dst_nested, "keep.txt")) == "keep-me"
      assert File.read!(file_a) == "earlier"
      assert File.read!(Path.join(src_nested, "keep.txt")) == "keep-me"

      state = attach_session(make_state(dir), session_id, session)

      updated =
        ProjectMove.receive_event(state, {:moved, session_id, canon_target, :prompt, result})

      assert Project.root(updated.interaction.project_server) == canon_target
      assert canon_target in Project.known_projects(updated.interaction.project_server)
      assert updated.workspace.file_tree.project_root == canon_target

      assert updated.shell_runtime.state.notice.message =~
               Minga.Project.collapse_home(canon_target)

      assert updated.shell_runtime.state.notice.message =~ Minga.Project.collapse_home(file_a)
      assert updated.shell_runtime.state.notice.message =~ Minga.Project.collapse_home(src_nested)

      assert :ok = Session.send_prompt(session, "follow up after recoverable copy")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    end

    test "preserves a write through a source file handle open before cross-volume move",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "store")
      session_id = "session-exdev-open-handle-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_notes = Path.join(scratch_dir, "notes.md")
      File.write!(src_notes, "v1\n")

      {:ok, handle} = :file.open(src_notes, [:append, :raw])

      try do
        outside =
          Path.join(
            System.tmp_dir!(),
            "minga-exdev-open-handle-#{System.unique_integer([:positive])}"
          )

        on_exit(fn -> File.rm_rf!(outside) end)
        target = Path.join(outside, "exdev-open-handle-target")
        File.mkdir_p!(Path.join(target, ".git"))
        {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
        dst_notes = Path.join(canon_target, "notes.md")

        session =
          start_native_scratch_session(dir, store_dir,
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        assert :ok = Session.subscribe(session)
        assert :ok = Session.send_prompt(session, "first turn before move")
        assert_receive {:agent_event, ^session, {:status_changed, :idle}}

        parent = self()

        assert {:ok_with_warning, ^canon_target, false, true,
                [{:source_retained_recoverable, ^src_notes, ^dst_notes}]} =
                 result =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:existing, canon_target},
                   true,
                   exdev_fn: fn _ -> true end,
                   cp_fn: fn src, dst ->
                     res = File.cp_r(src, dst)
                     :ok = :file.write(handle, "v2-via-open-handle\n")
                     :ok = :file.sync(handle)
                     res
                   end,
                   rm_fn: fn path ->
                     send(parent, {:unexpected_rm, path})
                     File.rm_rf(path)
                   end
                 )

        :ok = :file.write(handle, "v3-after-move\n")
        :ok = :file.sync(handle)

        refute_received {:unexpected_rm, _}
        assert Session.working_folder(session) == {:project, canon_target}
        assert File.read!(dst_notes) == "v1\n"
        assert File.read!(src_notes) == "v1\nv2-via-open-handle\nv3-after-move\n"

        state = attach_session(make_state(dir), session_id, session)

        updated =
          ProjectMove.receive_event(state, {:moved, session_id, canon_target, :prompt, result})

        assert Project.root(updated.interaction.project_server) == canon_target
        assert canon_target in Project.known_projects(updated.interaction.project_server)
        assert updated.workspace.file_tree.project_root == canon_target

        assert updated.shell_runtime.state.notice.message =~
                 Minga.Project.collapse_home(canon_target)

        assert updated.shell_runtime.state.notice.message =~
                 Minga.Project.collapse_home(src_notes)

        assert :ok = Session.send_prompt(session, "follow up after open handle write")
        assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      after
        :file.close(handle)
      end
    end

    test "keeps entire :exdev source tree intact in scratch when Session refuses the move",
         %{tmp_dir: dir} do
      session_id = "session-exdev-refusal-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      src_nested = Path.join(scratch_dir, "nested")
      File.mkdir_p!(src_nested)
      File.write!(file_a, "alpha")
      File.write!(Path.join(src_nested, "child.txt"), "nested-content")

      blocked_store = Path.join(dir, "blocked-exdev-store")
      File.write!(blocked_store, "not a directory")

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: blocked_store,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "exdev-refused-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      dst_a = Path.join(canon_target, "a.txt")
      dst_nested = Path.join(canon_target, "nested")

      assert {:error, {:copied_files_remaining, _reason, [^dst_a, ^dst_nested]} = err} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 exdev_fn: fn _ -> true end
               )

      formatted = ProjectMove.format_error(err)
      assert formatted =~ Minga.Project.collapse_home(dst_a)
      assert formatted =~ Minga.Project.collapse_home(dst_nested)

      assert Session.working_folder(session) == scratch
      assert File.read!(file_a) == "alpha"
      assert File.read!(Path.join(src_nested, "child.txt")) == "nested-content"
      assert File.read!(dst_a) == "alpha"
      assert File.read!(Path.join(dst_nested, "child.txt")) == "nested-content"
    end

    test "preserves 0o700 mode on cross-volume directory copies via private staging",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "store")
      session_id = "session-exdev-0700-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      secret_dir = Path.join(scratch_dir, "private")
      sub_dir = Path.join(secret_dir, "sub")
      key_file = Path.join(sub_dir, "key.txt")
      link_file = Path.join(secret_dir, "latest")
      File.mkdir_p!(sub_dir)
      File.write!(key_file, "secret-key")
      File.chmod!(key_file, 0o600)
      File.ln_s!("sub/key.txt", link_file)
      File.chmod!(sub_dir, 0o700)
      File.chmod!(secret_dir, 0o700)

      outside =
        Path.join(
          System.tmp_dir!(),
          "minga-exdev-0700-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm_rf!(outside) end)
      target = Path.join(outside, "exdev-0700-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      dst_secret = Path.join(canon_target, "private")

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert {:ok_with_warning, ^canon_target, false, true,
              [{:source_retained_recoverable, ^secret_dir, ^dst_secret}]} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 exdev_fn: fn _ -> true end
               )

      assert File.lstat!(dst_secret).mode == 0o40700
      assert File.lstat!(Path.join(dst_secret, "sub")).mode == 0o40700
      assert File.lstat!(Path.join([dst_secret, "sub", "key.txt"])).mode == 0o100600
      assert File.read!(Path.join([dst_secret, "sub", "key.txt"])) == "secret-key"
      assert File.read_link!(Path.join(dst_secret, "latest")) == "sub/key.txt"
      refute Enum.any?(File.ls!(canon_target), &String.starts_with?(&1, ".minga-stage-"))
      assert File.read!(key_file) == "secret-key"
    end

    test "refuses without overwriting when a destination entry appears between validation and same-volume publication",
         %{tmp_dir: dir} do
      session_id = "session-forward-race-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_a = Path.join(scratch_dir, "a.txt")
      src_b = Path.join(scratch_dir, "b.txt")
      File.write!(src_a, "from-scratch-a")
      File.write!(src_b, "from-scratch-b")

      target = Path.join(dir, "forward-race-target")
      File.mkdir_p!(target)
      dst_a = Path.join(target, "a.txt")
      dst_b = Path.join(target, "b.txt")

      assert {:error, {:collision, ^dst_b}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 before_publish_fn: fn _src, dst ->
                   if dst == dst_b, do: File.write!(dst_b, "appeared-in-dst")
                 end
               )

      assert File.read!(dst_b) == "appeared-in-dst"
      assert File.read!(src_a) == "from-scratch-a"
      assert File.read!(src_b) == "from-scratch-b"
      refute File.exists?(dst_a)

      # Also confirm an empty directory appearing at dst is never replaced by a forward directory move.
      src_dir = Path.join(scratch_dir, "c_dir")
      dst_dir = Path.join(target, "c_dir")
      File.mkdir_p!(src_dir)
      File.write!(Path.join(src_dir, "child.txt"), "dir-child")
      File.rm!(dst_b)

      assert {:error, {:collision, ^dst_dir}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 before_publish_fn: fn _src, dst ->
                   if dst == dst_dir, do: File.mkdir!(dst_dir)
                 end
               )

      assert File.ls!(dst_dir) == []
      assert File.read!(Path.join(src_dir, "child.txt")) == "dir-child"
    end

    test "refuses without overwriting when a scratch entry is recreated between refusal and same-volume rollback publication",
         %{tmp_dir: dir} do
      session_id = "session-rollback-race-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      file_a = Path.join(scratch_dir, "a.txt")
      file_b = Path.join(scratch_dir, "b.txt")
      File.write!(file_a, "original-a")
      File.write!(file_b, "original-b")

      target = Path.join(dir, "rollback-race-target")
      File.mkdir_p!(target)
      dst_a = Path.join(target, "a.txt")

      assert {:error,
              {:rollback_failed, {:file_move_failed, ^file_b, {:copy_failed, ^file_b, :eio}},
               [{:collision, ^file_a}]}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 exdev_fn: &(Path.basename(&1) == "b.txt"),
                 cp_fn: fn src, _dst -> {:error, :eio, src} end,
                 before_publish_fn: fn src, dst ->
                   if src == dst_a and dst == file_a do
                     File.write!(file_a, "recreated-during-rollback")
                   end
                 end
               )

      assert File.read!(file_a) == "recreated-during-rollback"
      assert File.read!(dst_a) == "original-a"
      assert File.read!(file_b) == "original-b"
    end

    test "moves a non-empty 0o555 directory cleanly on the same volume without losing permissions",
         %{tmp_dir: dir} do
      session_id = "session-same-0555-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      target = Path.join(dir, "same-0555-target")
      File.mkdir_p!(target)

      ro_dir = Path.join(scratch_dir, "readonly")
      sub_ro = Path.join(ro_dir, "sub")
      data_file = Path.join(sub_ro, "data.txt")
      dst_ro = Path.join(target, "readonly")
      dst_sub_ro = Path.join(dst_ro, "sub")

      on_exit(fn ->
        for path <- [sub_ro, ro_dir, dst_sub_ro, dst_ro],
            File.exists?(path),
            do: File.chmod(path, 0o700)

        File.rm_rf(scratch_dir)
      end)

      File.mkdir_p!(sub_ro)
      File.write!(data_file, "read-only-tree")
      File.chmod!(sub_ro, 0o555)
      File.chmod!(ro_dir, 0o555)

      assert :ok = ProjectMove.move_scratch_files(scratch_dir, target)
      refute File.exists?(scratch_dir)
      assert File.lstat!(dst_ro).mode == 0o40555
      assert File.lstat!(dst_sub_ro).mode == 0o40555
      assert File.read!(Path.join(dst_sub_ro, "data.txt")) == "read-only-tree"
    end

    test "copies a non-empty 0o555 directory cleanly cross-volume without getting stuck at 0o700",
         %{tmp_dir: dir} do
      session_id = "session-exdev-0555-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      target = Path.join(dir, "exdev-0555-target")
      File.mkdir_p!(target)

      ro_dir = Path.join(scratch_dir, "readonly")
      sub_ro = Path.join(ro_dir, "sub")
      data_file = Path.join(sub_ro, "data.txt")
      dst_ro = Path.join(target, "readonly")
      dst_sub_ro = Path.join(dst_ro, "sub")

      on_exit(fn ->
        for path <- [sub_ro, ro_dir, dst_sub_ro, dst_ro],
            File.exists?(path),
            do: File.chmod(path, 0o700)

        File.rm_rf(scratch_dir)
      end)

      File.mkdir_p!(sub_ro)
      File.write!(data_file, "read-only-tree")
      File.chmod!(sub_ro, 0o555)
      File.chmod!(ro_dir, 0o555)

      assert {:ok_with_warning, [{:source_retained_recoverable, ^ro_dir, ^dst_ro}]} =
               ProjectMove.move_scratch_files(scratch_dir, target, exdev_fn: fn _ -> true end)

      assert File.lstat!(dst_ro).mode == 0o40555
      assert File.lstat!(dst_sub_ro).mode == 0o40555
      assert File.read!(Path.join(dst_sub_ro, "data.txt")) == "read-only-tree"
      assert File.lstat!(ro_dir).mode == 0o40555
      assert File.read!(data_file) == "read-only-tree"
      refute Enum.any?(File.ls!(target), &String.starts_with?(&1, ".minga-stage-"))
    end

    test "rolls back already-moved children and removes empty dst on mid-directory failure",
         %{tmp_dir: dir} do
      session_id = "session-mid-dir-rollback-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      target = Path.join(dir, "mid-dir-target")
      File.mkdir_p!(target)

      dir_a = Path.join(scratch_dir, "dir_a")
      locked_child = Path.join(dir_a, "z_locked")
      first_child = Path.join(dir_a, "a_first.txt")

      on_exit(fn ->
        for path <- [dir_a, locked_child], File.exists?(path), do: File.chmod(path, 0o700)
        File.rm_rf(scratch_dir)
      end)

      File.mkdir_p!(locked_child)
      File.write!(first_child, "first-child")
      File.chmod!(locked_child, 0o000)
      File.chmod!(dir_a, 0o555)

      assert {:error, {:file_move_failed, ^dir_a, :eacces}} =
               ProjectMove.move_scratch_files(scratch_dir, target)

      assert File.read!(first_child) == "first-child"
      assert File.lstat!(dir_a).mode == 0o40555
      refute File.exists?(Path.join(target, "dir_a"))
    end

    test "leaves an existing staging directory untouched when staging_root hits :eexist",
         %{tmp_dir: dir} do
      session_id = "session-stage-eexist-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_file = Path.join(scratch_dir, "notes.txt")
      File.write!(src_file, "scratch-notes")

      target = Path.join(dir, "stage-eexist-target")
      existing_stage = Path.join(target, ".minga-stage-existing")
      File.mkdir_p!(existing_stage)
      keep_file = Path.join(existing_stage, "keep.txt")
      File.write!(keep_file, "precious")

      assert {:error, {:file_move_failed, ^src_file, {:copy_failed, ^existing_stage, :eexist}}} =
               ProjectMove.move_scratch_files(scratch_dir, target,
                 exdev_fn: fn _ -> true end,
                 staging_root: existing_stage
               )

      assert File.read!(keep_file) == "precious"
      assert File.read!(src_file) == "scratch-notes"
    end
  end

  describe "per-session pending tool-requested moves" do
    test "queues independent tool requests for two sessions and executes only the session that goes idle",
         %{tmp_dir: dir} do
      id_a = "session-tool-a-#{System.unique_integer([:positive])}"
      id_b = "session-tool-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)

      on_exit(fn ->
        File.rm_rf(dir_a)
        File.rm_rf(dir_b)
      end)

      session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: dir_a]
        )

      session_b =
        start_session(
          session_id: id_b,
          provider_opts: [working_folder: scratch_b, project_root: dir_b]
        )

      target_a = Path.join(dir, "proj-tool-a")
      target_b = Path.join(dir, "proj-tool-b")

      state =
        make_state(dir)
        |> attach_session(id_a, session_a)
        |> attach_session(id_b, session_b)
        |> Conversations.update(id_a, &Conversation.set_status(&1, :thinking))
        |> Conversations.update(id_b, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(id_a, target_a, true)
        |> ProjectMove.handle_tool_request(id_b, target_b, true)

      assert ProjectMove.pending_tool_moves(state) == %{id_a => target_a, id_b => target_b}

      # Session A finishes while Session B stays focused and busy.
      after_a =
        state
        |> Conversations.update(id_a, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session_a, :idle)
        |> await_event()
        |> await_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert Session.working_folder(session_b) == scratch_b
      assert ProjectMove.pending_tool_moves(after_a) == %{id_b => target_b}

      # Stale-busy race on a tool request re-queues for that exact session_id.
      requeued =
        ProjectMove.receive_event(
          after_a,
          {:prepared, id_b, session_b, target_b, :tool, {:error, :session_busy}}
        )

      assert ProjectMove.pending_tool_moves(requeued) == %{id_b => target_b}

      # Session B ends in :error and still drains its own pending move cleanly.
      after_b =
        requeued
        |> Conversations.update(id_b, &Conversation.set_status(&1, :error))
        |> ProjectMove.run_pending_if_idle(session_b, :error)
        |> await_event()
        |> await_event()

      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)
      assert Session.working_folder(session_b) == {:project, canon_b}
      assert ProjectMove.pending_tool_moves(after_b) == %{}
    end
  end

  describe "move guards" do
    test "refuses move during an active turn with the exact message", %{tmp_dir: dir} do
      session_id = "session-busy-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state =
        attach_session(make_state(dir), session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))

      refused = ProjectMove.open(state)

      assert refused.shell_runtime.state.notice.message ==
               "Stop the current turn before moving this chat."

      assert ProjectMove.busy_message() == "Stop the current turn before moving this chat."

      assert MoveTool.format_error(:session_busy) ==
               "Stop the current turn before moving this chat."
    end

    test "refuses move when the session has unreviewed edits in an open buffer", %{tmp_dir: dir} do
      session_id = "session-dirty-#{System.unique_integer([:positive])}"
      proj = Path.join(dir, "proj")
      File.mkdir_p!(Path.join(proj, ".git"))
      {:ok, canon_proj} = Minga.Project.Root.canonical_path(proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_proj}, project_root: canon_proj]
        )

      file = Path.join(canon_proj, "a.ex")
      File.write!(file, "hello\n")
      buf = start_supervised!({BufferProcess, file_path: file})

      :ok =
        BufferProcess.apply_edit(
          buf,
          0,
          0,
          0,
          0,
          "edited ",
          Minga.Buffer.EditSource.minga(session_id, "call-1")
        )

      state = attach_session(make_state(dir), session_id, session)
      buffers = %Buffers{active: buf, list: [buf], active_index: 0}
      state = %{state | workspace: SessionState.activate_buffer(state.workspace, buffers)}

      assert ProjectMove.unreviewed_edits?(state, session_id)
      refused = ProjectMove.open(state)

      assert refused.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in current project before moving this chat."
    end
  end

  describe "move_to_project builtin tool approval gating" do
    test "declares move_to_project as approval-gated and destructive" do
      spec = Enum.find(Tools.specs(), &(&1.name == "move_to_project"))
      assert spec != nil
      assert spec.approval_level == :ask
      assert spec.source == :builtin
      assert Tools.destructive?("move_to_project", %{})
    end

    test "preview shows resolved canonical path and whether it will be created", %{tmp_dir: dir} do
      existing = Path.join(dir, "exists")
      missing = Path.join(dir, "will-create")
      File.mkdir_p!(existing)
      {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing)
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      canon_missing = Path.join(canon_dir, "will-create")

      {existing_preview, :not_file} =
        ToolApproval.prepare_preview("move_to_project", %{"path" => existing}, nil)

      assert "target: #{canon_existing}" in existing_preview.lines
      assert "status: existing directory" in existing_preview.lines

      {create_preview, :not_file} =
        ToolApproval.prepare_preview("move_to_project", %{"path" => missing}, nil)

      assert "target: #{canon_missing}" in create_preview.lines
      assert Enum.any?(create_preview.lines, &(&1 =~ "will be created"))

      {broad_preview, :not_file} =
        ToolApproval.prepare_preview("move_to_project", %{"path" => "~"}, nil)

      assert Enum.any?(broad_preview.lines, &(&1 =~ "too broad"))
    end

    test "MoveToProject prompt delegates to ProjectMove" do
      assert MovePrompt.label() == "Move chat to project: "
    end
  end
end
