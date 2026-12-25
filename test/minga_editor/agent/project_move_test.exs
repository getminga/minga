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
  alias MingaEditor.Commands.Launchpad
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.Input.NewProjectModal
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @moduletag :tmp_dir

  defp make_state(tmp_dir) do
    base = TestHelpers.base_state(rendering: :disabled)
    config_file = Path.join(tmp_dir, "known-projects")

    project_server =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         known_projects_file: config_file,
         file_find_module: Minga.Project.SlowFileFind},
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

  defp wait_for_queued_call(pid, call_tag) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    do_wait_for_queued_call(pid, call_tag, deadline)
  end

  defp do_wait_for_queued_call(pid, call_tag, deadline) do
    {:messages, messages} = Process.info(pid, :messages)

    if Enum.any?(messages, fn
         {:"$gen_call", _from, ^call_tag} -> true
         {:"$gen_call", _from, {^call_tag, _arg}} -> true
         _ -> false
       end) do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("Timed out waiting for #{inspect(call_tag)} to arrive in #{inspect(pid)} mailbox")
      end

      :erlang.yield()
      do_wait_for_queued_call(pid, call_tag, deadline)
    end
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
        |> Launchpad.new_project_modal_change(new_path)
        |> Launchpad.new_project_modal_submit()
        |> await_event()

      assert File.dir?(Path.join(new_path, ".git"))
      assert done.shell_runtime.state.notice.message =~ "Created project:"
      assert done.shell_runtime.state.modal == :none
    end

    defp enter_submitting(state, path) do
      changed =
        state
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(path)

      {:new_project, %NewProjectPayload{} = payload} = changed.shell_runtime.state.modal
      ModalWorkflow.transition(changed, {:new_project, NewProjectPayload.submitting(payload)})
    end

    test "successful creation registers the project, updates the file tree, and opens Home", %{
      tmp_dir: dir
    } do
      outside =
        Path.join(System.tmp_dir!(), "minga-home-proj-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      new_path = Path.join(outside, "fresh-home-app")
      File.mkdir_p!(Path.join(new_path, ".git"))
      {:ok, canonical} = Minga.Project.Root.canonical_path(new_path)

      state = make_state(dir)
      # Start from a buffer tab so opening Home has to leave the buffer and enter Launchpad.
      assert is_pid(state.workspace.buffers.active)
      assert state.workspace.launchpad == nil

      submitting = enter_submitting(state, new_path)
      {:new_project, %NewProjectPayload{attempt: attempt}} = submitting.shell_runtime.state.modal

      done =
        ProjectMove.receive_event(
          submitting,
          {:project_created, {:modal, attempt}, {:ok, canonical, true}}
        )

      assert done.shell_runtime.state.modal == :none
      assert canonical in Project.known_projects(state.interaction.project_server)
      assert Project.root(state.interaction.project_server) == canonical
      assert done.workspace.file_tree.project_root == canonical
      assert done.workspace.buffers.active == nil

      assert %{place: :project, root: ^canonical} = done.workspace.launchpad
      assert done.shell_runtime.state.notice.message =~ "Created project:"
    end

    test "opening an existing git repo through New project registers it and opens Home", %{
      tmp_dir: dir
    } do
      outside =
        Path.join(System.tmp_dir!(), "minga-existing-home-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      existing_path = Path.join(outside, "existing-app")
      File.mkdir_p!(Path.join(existing_path, ".git"))
      {:ok, canonical} = Minga.Project.Root.canonical_path(existing_path)

      state = make_state(dir)

      done =
        state
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(existing_path)
        |> Launchpad.new_project_modal_submit()
        |> await_event()

      assert done.shell_runtime.state.modal == :none
      assert canonical in Project.known_projects(state.interaction.project_server)
      assert Project.root(state.interaction.project_server) == canonical
      assert done.workspace.file_tree.project_root == canonical
      assert %{place: :project, root: ^canonical} = done.workspace.launchpad
      assert done.shell_runtime.state.notice.message =~ "Activated project:"
    end

    test "activation failure after creation closes the modal and reports a failure without opening Home",
         %{tmp_dir: dir} do
      outside =
        Path.join(System.tmp_dir!(), "minga-activate-fail-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      new_path = Path.join(outside, "broken-activate-app")
      File.mkdir_p!(Path.join(new_path, ".git"))
      {:ok, canonical} = Minga.Project.Root.canonical_path(new_path)

      state = make_state(dir)
      project_server = state.interaction.project_server

      submitting = enter_submitting(state, new_path)
      {:new_project, %NewProjectPayload{attempt: attempt}} = submitting.shell_runtime.state.modal

      # Simulate project service unavailability when activating the newly created folder.
      GenServer.stop(project_server)

      gui_state = %{submitting | frontend: %{submitting.frontend | backend: :gui}}

      failed =
        ProjectMove.receive_event(
          gui_state,
          {:project_created, {:modal, attempt}, {:ok, canonical, true}}
        )

      assert RenderCorrelation.scheduled?(failed.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      assert failed.shell_runtime.state.modal == :none
      assert failed.workspace.launchpad == nil
      assert failed.shell_runtime.state.notice.message == nil

      assert [%{level: :error, title: "Project activation failed", body: body}] =
               failed.feedback.notifications.items

      assert body =~ Project.collapse_home(canonical)
    end

    test "async filesystem failure renders inline in the dialog and leaves the path editable", %{
      tmp_dir: dir
    } do
      ro_dir = Path.join(dir, "readonly-parent")
      File.mkdir_p!(ro_dir)
      File.chmod!(ro_dir, 0o555)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)
      bad_path = Path.join(ro_dir, "blocked-app")

      base = make_state(dir)
      state = %{base | frontend: %{base.frontend | backend: :gui}}

      failed =
        state
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(bad_path)
        |> Launchpad.new_project_modal_submit()
        |> await_event()

      assert RenderCorrelation.scheduled?(failed.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^bad_path,
                error: error
              }} = failed.shell_runtime.state.modal

      assert error =~ "Could not create"

      # Path remains editable via modal keyboard input after an inline async error.
      {:handled, after_backspace} = NewProjectModal.handle_key(failed, 127, 0)

      assert {:new_project, %NewProjectPayload{path_text: edited_path, error: ""}} =
               after_backspace.shell_runtime.state.modal

      assert edited_path == String.slice(bad_path, 0..-2//1)

      {:handled, after_type} = NewProjectModal.handle_key(after_backspace, ?z, 0)

      assert {:new_project, %NewProjectPayload{path_text: typed_path}} =
               after_type.shell_runtime.state.modal

      assert typed_path == edited_path <> "z"
    end

    test "async git init failure renders inline in the dialog and leaves the path editable", %{
      tmp_dir: dir
    } do
      new_path = Path.join(dir, "git-fail-app")
      base = make_state(dir)
      state = %{base | frontend: %{base.frontend | backend: :gui}}

      submitting = enter_submitting(state, new_path)

      {:new_project, %NewProjectPayload{attempt: attempt, submitting?: true}} =
        submitting.shell_runtime.state.modal

      assert is_reference(attempt)

      failed =
        ProjectMove.receive_event(
          submitting,
          {:project_created, {:modal, attempt},
           {:error, {:git_init_failed, new_path, "fatal: init error"}}}
        )

      assert RenderCorrelation.scheduled?(failed.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^new_path,
                error: error
              }} = failed.shell_runtime.state.modal

      assert error =~ "git init failed: fatal: init error"

      {:handled, after_backspace} = NewProjectModal.handle_key(failed, 127, 0)

      assert {:new_project, %NewProjectPayload{submitting?: false, error: ""}} =
               after_backspace.shell_runtime.state.modal
    end

    test "cancelled attempt cannot dismiss or alter a reopened dialog and reports completed creation against its own path",
         %{tmp_dir: dir} do
      outside =
        Path.join(System.tmp_dir!(), "minga-cancel-reopen-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      first_path = Path.join(outside, "first-app")
      File.mkdir_p!(Path.join(first_path, ".git"))
      {:ok, canon_first} = Minga.Project.Root.canonical_path(first_path)
      second_path = Path.join(outside, "second-draft-app")

      state = make_state(dir)

      # Start first attempt, cancel it, then reopen with an unrelated draft.
      first_submitting = enter_submitting(state, first_path)

      {:new_project, %NewProjectPayload{attempt: first_attempt}} =
        first_submitting.shell_runtime.state.modal

      reopened =
        first_submitting
        |> Launchpad.new_project_modal_cancel()
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(second_path)

      after_old_complete =
        ProjectMove.receive_event(
          reopened,
          {:project_created, {:modal, first_attempt}, {:ok, canon_first, true}}
        )

      # New dialog and its draft remain intact; it was neither closed nor switched to Home.
      assert {:new_project,
              %NewProjectPayload{
                path_text: ^second_path,
                submitting?: false,
                error: ""
              }} = after_old_complete.shell_runtime.state.modal

      assert after_old_complete.workspace.launchpad == nil
      assert Project.root(state.interaction.project_server) == nil

      # Completed creation is still registered and reported against its own path.
      assert canon_first in Project.known_projects(state.interaction.project_server)

      assert after_old_complete.shell_runtime.state.notice.message ==
               "Created project: #{Project.collapse_home(canon_first)}"
    end

    test "stale failure from a cancelled attempt does not alter a newly submitted dialog", %{
      tmp_dir: dir
    } do
      first_path = Path.join(dir, "cancelled-fail")
      second_path = Path.join(dir, "active-second")
      File.mkdir_p!(Path.join(second_path, ".git"))

      state = make_state(dir)

      first_submitting = enter_submitting(state, first_path)

      {:new_project, %NewProjectPayload{attempt: first_attempt}} =
        first_submitting.shell_runtime.state.modal

      second_submitting =
        first_submitting
        |> Launchpad.new_project_modal_cancel()
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(second_path)
        |> Launchpad.new_project_modal_submit()

      {:new_project, %NewProjectPayload{attempt: second_attempt}} =
        second_submitting.shell_runtime.state.modal

      assert second_attempt != first_attempt

      after_stale_error =
        ProjectMove.receive_event(
          second_submitting,
          {:project_created, {:modal, first_attempt},
           {:error, {:mkdir_failed, first_path, :eacces}}}
        )

      assert {:new_project,
              %NewProjectPayload{
                attempt: ^second_attempt,
                submitting?: true,
                path_text: ^second_path,
                error: ""
              }} = after_stale_error.shell_runtime.state.modal

      # Second attempt completes cleanly and opens Home.
      done = await_event(after_stale_error)
      {:ok, canon_second} = Minga.Project.Root.canonical_path(second_path)
      assert done.shell_runtime.state.modal == :none
      assert %{place: :project, root: ^canon_second} = done.workspace.launchpad
    end

    test "late path edit while submitting is ignored so original creation and failure results still land",
         %{tmp_dir: dir} do
      outside =
        Path.join(System.tmp_dir!(), "minga-late-edit-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      submitted_path = Path.join(outside, "submitted-app")
      File.mkdir_p!(Path.join(submitted_path, ".git"))
      {:ok, canonical} = Minga.Project.Root.canonical_path(submitted_path)

      state = make_state(dir)

      submitting = enter_submitting(state, submitted_path)

      {:new_project, %NewProjectPayload{attempt: attempt, submitting?: true}} =
        submitting.shell_runtime.state.modal

      after_late_edit =
        Launchpad.new_project_modal_change(submitting, Path.join(outside, "late-edit"))

      assert {:new_project,
              %NewProjectPayload{
                attempt: ^attempt,
                submitting?: true,
                path_text: ^submitted_path
              }} = after_late_edit.shell_runtime.state.modal

      done =
        ProjectMove.receive_event(
          after_late_edit,
          {:project_created, {:modal, attempt}, {:ok, canonical, true}}
        )

      assert done.shell_runtime.state.modal == :none
      assert canonical in Project.known_projects(state.interaction.project_server)
      assert %{place: :project, root: ^canonical} = done.workspace.launchpad

      assert done.shell_runtime.state.notice.message ==
               "Created project: #{Project.collapse_home(canonical)}"

      # Same protection for inline async failures after a late edit while submitting.
      ro_dir = Path.join(dir, "late-edit-ro")
      File.mkdir_p!(ro_dir)
      File.chmod!(ro_dir, 0o555)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)
      blocked_path = Path.join(ro_dir, "blocked-after-late-edit")

      submitting_fail =
        %{state | frontend: %{state.frontend | backend: :gui}}
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(blocked_path)
        |> Launchpad.new_project_modal_submit()
        |> Launchpad.new_project_modal_change(Path.join(dir, "ignored-late-edit"))

      failed = await_event(submitting_fail)
      assert RenderCorrelation.scheduled?(failed.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                path_text: ^blocked_path,
                error: error
              }} = failed.shell_runtime.state.modal

      assert error =~ "Could not create"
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

      # Resolving the persistence failure allows the chat to retry cleanly.
      File.rm!(blocked_store)
      File.mkdir_p!(blocked_store)

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.read!(Path.join(canon_target, "keep-me.ex")) == "defmodule KeepMe do end"
      refute File.exists?(scratch_dir)
    end

    test "directory-creation .git collision keeps chat in scratch, cleans up created dir, and retries after resolving",
         %{tmp_dir: dir} do
      session_id = "session-git-collision-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      assert :ok = Minga.Git.System.init_repo(scratch_dir)
      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      state = attach_session(make_state(dir), session_id, session)
      target = Path.join(dir, "new-parent/brand-new-git-proj")

      prompted = state |> ProjectMove.submit_target(target) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               prompted.shell_runtime.state.modal

      failed = MoveToProjectConfirm.on_submit("y", prompted, context) |> await_event()

      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      expected_collision = Path.join([canon_dir, "new-parent", "brand-new-git-proj", ".git"])

      assert failed.shell_runtime.state.notice.message =~
               "#{Project.collapse_home(expected_collision)} already exists."

      assert Session.working_folder(session) == scratch
      assert File.dir?(Path.join(scratch_dir, ".git"))
      assert File.read!(proto) == "defmodule Proto do end"
      refute File.exists?(Path.join(dir, "new-parent"))

      refute Project.root(state.interaction.project_server) ==
               Path.join(canon_dir, "new-parent/brand-new-git-proj")

      refute Enum.any?(Session.messages(session), fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)

      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}

      # Removing .git from scratch resolves the collision and lets the retry succeed.
      File.rm_rf!(Path.join(scratch_dir, ".git"))

      retried_prompt = failed |> ProjectMove.submit_target(target) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: retry_ctx}}} =
               retried_prompt.shell_runtime.state.modal

      moved = MoveToProjectConfirm.on_submit("y", retried_prompt, retry_ctx) |> await_event()
      canon_target = Path.join([canon_dir, "new-parent", "brand-new-git-proj"])

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.dir?(Path.join(canon_target, ".git"))
      assert File.read!(Path.join(canon_target, "proto.ex")) == "defmodule Proto do end"
      refute File.exists?(scratch_dir)
      assert moved.shell_runtime.state.notice.message =~ "moved chat and scratch files"

      # Answering "n" when scratch has .git moves the chat to the new project and keeps scratch intact.
      session_n_id = "session-git-no-move-#{System.unique_integer([:positive])}"
      {:scratch, scratch_n} = scratch_n_folder = WorkingFolder.scratch(session_n_id)
      on_exit(fn -> File.rm_rf(scratch_n) end)
      assert :ok = Minga.Git.System.init_repo(scratch_n)
      File.write!(Path.join(scratch_n, "keep.ex"), "keep")

      session_n =
        start_session(
          session_id: session_n_id,
          provider_opts: [working_folder: scratch_n_folder, project_root: scratch_n]
        )

      state_n = attach_session(make_state(dir), session_n_id, session_n)
      target_n = Path.join(dir, "new-proj-no-move")
      prompted_n = state_n |> ProjectMove.submit_target(target_n) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_n}}} =
               prompted_n.shell_runtime.state.modal

      moved_n = MoveToProjectConfirm.on_submit("n", prompted_n, ctx_n) |> await_event()
      {:ok, canon_target_n} = Minga.Project.Root.canonical_path(target_n)
      assert Session.working_folder(session_n) == {:project, canon_target_n}
      assert File.dir?(Path.join(scratch_n, ".git"))
      assert File.read!(Path.join(scratch_n, "keep.ex")) == "keep"
      refute File.exists?(Path.join(canon_target_n, "keep.ex"))
      assert moved_n.shell_runtime.state.notice.message =~ "Created project"
    end

    test "rolls back staged files and created directories on mid-transfer errors and concurrent collisions without overwriting destination",
         %{tmp_dir: dir} do
      session_id = "session-midtransfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "a_first.txt"), "first")
      File.mkdir_p!(Path.join(scratch_dir, "nested"))
      File.write!(Path.join(scratch_dir, "nested/b_second.txt"), "second")
      File.write!(Path.join(scratch_dir, "c_third.txt"), "third")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)

      # Existing target with a preexisting file and a concurrent collision on c_third.txt after transfer begins.
      existing_target = Path.join(dir, "mid-existing")
      File.mkdir_p!(existing_target)
      {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing_target)
      preexisting = Path.join(canon_existing, "keep.txt")
      File.write!(preexisting, "untouched")

      racing_link_fn = fn src, dst ->
        if Path.basename(dst) == "c_third.txt" do
          File.write!(dst, "appeared-concurrently")
        end

        File.ln(src, dst)
      end

      assert {:error, {:collision, colliding_c}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_existing},
                 true,
                 link_fn: racing_link_fn
               )

      assert colliding_c == Path.join(canon_existing, "c_third.txt")
      assert Session.working_folder(session) == scratch
      assert File.read!(preexisting) == "untouched"
      assert File.read!(colliding_c) == "appeared-concurrently"
      refute File.exists?(Path.join(canon_existing, "a_first.txt"))
      refute File.exists?(Path.join(canon_existing, "nested"))
      assert File.read!(Path.join(scratch_dir, "a_first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "nested/b_second.txt")) == "second"
      assert File.read!(Path.join(scratch_dir, "c_third.txt")) == "third"

      # Transfer error mid-way targeting a newly created directory removes the new directory and staged entries.
      new_target = Path.join(dir, "new-mid/proj")

      failing_link_fn = fn src, dst ->
        if Path.basename(dst) == "c_third.txt" do
          {:error, :enospc}
        else
          File.ln(src, dst)
        end
      end

      assert {:error, {:file_move_failed, _, :enospc}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 link_fn: failing_link_fn
               )

      assert Session.working_folder(session) == scratch
      refute File.exists?(Path.join(dir, "new-mid"))
      assert File.read!(Path.join(scratch_dir, "a_first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "nested/b_second.txt")) == "second"
      assert File.read!(Path.join(scratch_dir, "c_third.txt")) == "third"

      # Retrying after removing the concurrent collision succeeds.
      File.rm!(colliding_c)

      assert {:ok, ^canon_existing, false, true} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_existing}, true)

      assert Session.working_folder(session) == {:folder, canon_existing}
      assert File.read!(preexisting) == "untouched"
      assert File.read!(Path.join(canon_existing, "a_first.txt")) == "first"
      assert File.read!(Path.join(canon_existing, "nested/b_second.txt")) == "second"
      assert File.read!(Path.join(canon_existing, "c_third.txt")) == "third"
      refute File.exists?(scratch_dir)
    end

    test "copied transfers preserve files, modes, symlinks, refuse collisions, and roll back cleanly",
         %{tmp_dir: dir} do
      copy_link = &File.ln/2

      session_id = "session-exdev-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)

      on_exit(fn ->
        if File.exists?(Path.join(scratch_dir, "ro_dir")),
          do: File.chmod(Path.join(scratch_dir, "ro_dir"), 0o700)

        File.rm_rf(scratch_dir)
      end)

      script = Path.join(scratch_dir, "run.sh")
      File.write!(script, "#!/bin/sh\necho hi\n")
      File.chmod!(script, 0o755)

      ro_dir = Path.join(scratch_dir, "ro_dir")
      File.mkdir_p!(ro_dir)
      nested_file = Path.join(ro_dir, "data.bin")
      large_payload = :binary.copy(<<1, 2, 3, 4>>, 20_000)
      File.write!(nested_file, large_payload)
      File.chmod!(nested_file, 0o444)
      File.chmod!(ro_dir, 0o555)

      dangling_in_scratch = Path.join(scratch_dir, "dangling_link")
      File.ln_s!("/nonexistent/target", dangling_in_scratch)

      # 1. Cross-volume dangling symlink collision never overwrites destination symlink and rolls back prior entries.
      dest_collision = Path.join(dir, "exdev-collision")
      File.mkdir_p!(dest_collision)
      dangling_in_dest = Path.join(dest_collision, "run.sh")
      File.ln_s!(Path.join(dir, "missing-dest"), dangling_in_dest)

      blocked_store = Path.join(dir, "exdev-blocked-store")
      File.write!(blocked_store, "not a directory")

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: blocked_store,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)

      assert {:error, {:collision, ^dangling_in_dest}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, dest_collision},
                 true,
                 link_fn: copy_link
               )

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling_in_dest)
      assert Session.working_folder(session) == scratch
      assert File.exists?(script)

      # 2. Cross-volume mid-transfer error when run.sh appears concurrently after preflight rolls back dangling_link and ro_dir.
      dest_race = Path.join(dir, "exdev-race")
      File.mkdir_p!(dest_race)
      {:ok, canon_race} = Minga.Project.Root.canonical_path(dest_race)
      preexisting_race = Path.join(canon_race, "existing.txt")
      File.write!(preexisting_race, "stay")

      exdev_race_link = fn tmp, dst ->
        if Path.basename(dst) == "run.sh" do
          File.ln_s!("/still/missing", dst)
        end

        File.ln(tmp, dst)
      end

      assert {:error, {:collision, race_dst}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_race},
                 true,
                 link_fn: exdev_race_link
               )

      assert race_dst == Path.join(canon_race, "run.sh")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(race_dst)
      assert File.read!(preexisting_race) == "stay"
      refute File.exists?(Path.join(canon_race, "dangling_link"))
      refute File.exists?(Path.join(canon_race, "ro_dir"))
      assert Session.working_folder(session) == scratch

      # 3. Cross-volume Session persistence failure rolls back staged files AND newly created directory.
      new_exdev_target = Path.join(dir, "exdev-new-parent/app")

      assert {:error, _persist_err} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_exdev_target},
                 true,
                 link_fn: copy_link
               )

      assert Session.working_folder(session) == scratch
      refute File.exists?(Path.join(dir, "exdev-new-parent"))
      assert File.exists?(script)
      assert File.read!(nested_file) == large_payload
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling_in_scratch)

      # 4. Fixing persistence lets the transfer succeed and preserves permissions, bytes, and symlinks.
      File.rm!(blocked_store)
      File.mkdir_p!(blocked_store)

      assert {:ok, canon_new_app, true, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_exdev_target},
                 true,
                 link_fn: copy_link
               )

      on_exit(fn ->
        if File.exists?(Path.join(canon_new_app, "ro_dir")),
          do: File.chmod(Path.join(canon_new_app, "ro_dir"), 0o700)
      end)

      assert Session.working_folder(session) == {:project, canon_new_app}
      refute File.exists?(scratch_dir)

      copied_script = Path.join(canon_new_app, "run.sh")
      assert File.read!(copied_script) == "#!/bin/sh\necho hi\n"
      {:ok, script_stat} = File.lstat(copied_script)
      assert Bitwise.band(script_stat.mode, 0o777) == 0o755

      copied_nested = Path.join(canon_new_app, "ro_dir/data.bin")
      assert File.read!(copied_nested) == large_payload
      {:ok, nested_stat} = File.lstat(copied_nested)
      assert Bitwise.band(nested_stat.mode, 0o777) == 0o444

      copied_symlink = Path.join(canon_new_app, "dangling_link")
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(copied_symlink)
      assert File.read_link!(copied_symlink) == "/nonexistent/target"
    end

    test "newly created target refuses publish when concurrent files or .git appear at target path",
         %{tmp_dir: dir} do
      session_id = "session-concurrent-new-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "a_first.txt"), "first")
      File.write!(Path.join(scratch_dir, "b_second.txt"), "second")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      new_target = Path.join(dir, "concurrent-new/app")
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      canon_new_target = Path.join(canon_dir, "concurrent-new/app")

      concurrent_link_fn = fn tmp, dst ->
        if Path.basename(dst) == "b_second.txt" do
          File.mkdir_p!(Path.join(new_target, ".git"))
          File.write!(Path.join(new_target, ".git/preexisting"), "do-not-delete")
          File.write!(Path.join(new_target, "concurrent.txt"), "keep-me")
        end

        File.ln(tmp, dst)
      end

      assert {:error, {:collision, ^canon_new_target}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 link_fn: concurrent_link_fn
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(new_target, "concurrent.txt")) == "keep-me"
      assert File.read!(Path.join(new_target, ".git/preexisting")) == "do-not-delete"
      refute File.exists?(Path.join(new_target, "a_first.txt"))
      assert File.read!(Path.join(scratch_dir, "a_first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "b_second.txt")) == "second"
    end

    test "rejects dangling symlink destination in ensure_project_dir, execute_move_io, and submit_target",
         %{tmp_dir: dir} do
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      dangling = Path.join(canon_dir, "dangling-dest")
      File.ln_s!(Path.join(canon_dir, "missing-target"), dangling)
      nested_under_dangling = Path.join(dangling, "nested-app")

      assert {:error, {:not_a_directory, ^dangling}} =
               ProjectMove.ensure_project_dir({:create, dangling})

      assert {:error, {:not_a_directory, ^dangling}} =
               ProjectMove.ensure_project_dir({:create, nested_under_dangling})

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling)

      session_id = "session-dangling-dest-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "proto.ex"), "proto")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert {:error, {:not_a_directory, ^dangling}} =
               ProjectMove.execute_move_io(session, scratch, {:create, dangling}, true)

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "proto.ex")) == "proto"
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling)

      # Empty scratch with submit_target rejects dangling symlink destination with a clear notice.
      empty_id = "session-dangling-empty-#{System.unique_integer([:positive])}"
      {:scratch, empty_dir} = empty_scratch = WorkingFolder.scratch(empty_id)
      on_exit(fn -> File.rm_rf(empty_dir) end)

      empty_session =
        start_session(
          session_id: empty_id,
          provider_opts: [working_folder: empty_scratch, project_root: empty_dir]
        )

      state = attach_session(make_state(dir), empty_id, empty_session)
      result = state |> ProjectMove.submit_target(dangling) |> await_event() |> await_event()

      assert result.shell_runtime.state.notice.message =~
               "#{Project.collapse_home(dangling)} exists and is not a directory."

      assert Session.working_folder(empty_session) == empty_scratch
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling)
    end

    test "refuses moving scratch into itself or a subdirectory of itself", %{tmp_dir: dir} do
      session_id = "session-self-move-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end")
      existing_sub = Path.join(scratch_dir, "existing-sub")
      File.mkdir_p!(existing_sub)
      nested_new = Path.join(scratch_dir, "nested-proj")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert {:error, {:cannot_move_into_self, ^nested_new}} =
               ProjectMove.move_scratch_files(scratch_dir, nested_new)

      assert {:error, {:cannot_move_into_self, ^nested_new}} =
               ProjectMove.execute_move_io(session, scratch, {:create, nested_new}, true)

      refute File.exists?(nested_new)
      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "proto.ex")) == "defmodule Proto do end"

      state = attach_session(make_state(dir), session_id, session)

      for target <- [scratch_dir, existing_sub, nested_new] do
        refused = state |> ProjectMove.submit_target(target) |> await_event()

        assert refused.shell_runtime.state.notice.message =~
                 "Cannot move scratch workspace into itself"

        assert Session.working_folder(session) == scratch
      end

      refute File.exists?(nested_new)
    end

    test "resolves delayed successful session commit after call timeout before touching staged or source files",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "delayed-store")
      File.mkdir_p!(store_dir)
      session_id = "session-delayed-ok-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end")

      test_pid = self()

      gated_injector = fn
        :before_session_snapshot_rename ->
          send(test_pid, {:rename_paused, self()})

          receive do
            {:release_rename, reply} -> reply
          end

        _other_point ->
          :ok
      end

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: gated_injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "delayed-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            scratch,
            {:existing, canon_target},
            true,
            session_timeout: 30,
            resolve_timeout: 10_000
          )
        end)

      assert_receive {:rename_paused, session_pid}
      wait_for_queued_call(session_pid, :working_folder_commit_status)

      # While the timeout resolution is pending, neither staged nor source files are deleted.
      assert File.read!(Path.join(canon_target, "proto.ex")) == "defmodule Proto do end"
      assert File.read!(proto) == "defmodule Proto do end"

      send(session_pid, {:release_rename, :ok})

      assert {:ok, ^canon_target, false, true} = Task.await(task)
      assert Session.working_folder(session) == {:project, canon_target}
      assert File.read!(Path.join(canon_target, "proto.ex")) == "defmodule Proto do end"
      refute File.exists?(scratch_dir)
    end

    test "rolls back staged files if a timed-out session call resolves as refused", %{
      tmp_dir: dir
    } do
      store_dir = Path.join(dir, "delayed-refuse-store")
      File.mkdir_p!(store_dir)
      session_id = "session-delayed-refuse-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end")

      test_pid = self()

      gated_injector = fn
        :before_session_snapshot_rename ->
          send(test_pid, {:rename_paused, self()})

          receive do
            {:release_rename, reply} -> reply
          end

        _other_point ->
          :ok
      end

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: gated_injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "delayed-refuse-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            scratch,
            {:existing, canon_target},
            true,
            session_timeout: 30,
            resolve_timeout: 10_000
          )
        end)

      assert_receive {:rename_paused, session_pid}
      wait_for_queued_call(session_pid, :working_folder_commit_status)

      send(session_pid, {:release_rename, {:error, :disk_full}})

      assert {:error, {:timeout, _}} = Task.await(task)
      assert Session.working_folder(session) == scratch
      refute File.exists?(Path.join(canon_target, "proto.ex"))
      assert File.read!(proto) == "defmodule Proto do end"
    end

    test "reconciles snapshot_commit_uncertain against persisted record on disk", %{
      tmp_dir: dir
    } do
      # Case 1: destination record is readable on disk, so the move completes cleanly.
      store_dir = Path.join(dir, "uncertain-store")
      File.mkdir_p!(store_dir)
      session_id = "session-uncertain-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end")

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: %{after_session_snapshot_rename: {:error, :after_rename}},
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "uncertain-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.read!(Path.join(canon_target, "proto.ex")) == "defmodule Proto do end"
      refute File.exists?(proto)

      restarted =
        start_session(
          persist?: true,
          session_store_dir: store_dir,
          provider_opts: [working_folder: {:project, canon_target}, project_root: canon_target]
        )

      assert :ok = Session.load_session(restarted, session_id)
      assert Session.working_folder(restarted) == {:project, canon_target}

      # Case 2: source record is still on disk, so the move rolls back cleanly.
      prev_store_dir = Path.join(dir, "uncertain-prev-store")
      File.mkdir_p!(prev_store_dir)
      prev_id = "session-uncertain-prev-#{System.unique_integer([:positive])}"
      {:scratch, prev_scratch_dir} = prev_scratch = WorkingFolder.scratch(prev_id)
      on_exit(fn -> File.rm_rf(prev_scratch_dir) end)
      prev_proto = Path.join(prev_scratch_dir, "proto.ex")
      File.write!(prev_proto, "keep-in-scratch")

      prev_record_path =
        Path.join(MingaAgent.SessionStore.sessions_dir(prev_store_dir), "#{prev_id}.json")

      {:ok, orig_bytes_ref} = start_supervised({Agent, fn -> nil end})

      restore_original_on_after_rename = fn ->
        case Agent.get(orig_bytes_ref, & &1) do
          nil ->
            :ok

          bytes ->
            File.write!(prev_record_path, bytes)
            {:error, :after_rename}
        end
      end

      prev_session =
        start_session(
          session_id: prev_id,
          persist?: true,
          session_store_dir: prev_store_dir,
          session_store_fault_injector: %{
            after_session_snapshot_rename: restore_original_on_after_rename
          },
          provider_opts: [working_folder: prev_scratch, project_root: prev_scratch_dir]
        )

      assert :ok =
               Session.change_working_folder(prev_session, prev_scratch, 30_000)

      Agent.update(orig_bytes_ref, fn _ -> File.read!(prev_record_path) end)

      prev_target = Path.join(dir, "uncertain-prev-target")
      File.mkdir_p!(Path.join(prev_target, ".git"))
      {:ok, canon_prev_target} = Minga.Project.Root.canonical_path(prev_target)

      assert {:error, :after_rename} =
               ProjectMove.execute_move_io(
                 prev_session,
                 prev_scratch,
                 {:existing, canon_prev_target},
                 true
               )

      assert Session.working_folder(prev_session) == prev_scratch
      assert File.read!(prev_proto) == "keep-in-scratch"
      refute File.exists?(Path.join(canon_prev_target, "proto.ex"))

      # Case 3: unreadable record stays uncertain and preserves both copies.
      bad_store_dir = Path.join(dir, "uncertain-bad-store")
      File.mkdir_p!(bad_store_dir)
      bad_id = "session-uncertain-bad-#{System.unique_integer([:positive])}"
      {:scratch, bad_scratch_dir} = bad_scratch = WorkingFolder.scratch(bad_id)
      on_exit(fn -> File.rm_rf(bad_scratch_dir) end)
      bad_proto = Path.join(bad_scratch_dir, "proto.ex")
      File.write!(bad_proto, "keep-both")

      bad_record_path =
        Path.join(MingaAgent.SessionStore.sessions_dir(bad_store_dir), "#{bad_id}.json")

      corrupt_after_rename = fn ->
        File.write!(bad_record_path, "not-valid-json")
        {:error, :after_rename}
      end

      bad_session =
        start_session(
          session_id: bad_id,
          persist?: true,
          session_store_dir: bad_store_dir,
          session_store_fault_injector: %{after_session_snapshot_rename: corrupt_after_rename},
          provider_opts: [working_folder: bad_scratch, project_root: bad_scratch_dir]
        )

      bad_target = Path.join(dir, "uncertain-bad-target")
      File.mkdir_p!(Path.join(bad_target, ".git"))
      {:ok, canon_bad_target} = Minga.Project.Root.canonical_path(bad_target)

      assert {:error, {:snapshot_commit_uncertain, :after_rename}} =
               ProjectMove.execute_move_io(
                 bad_session,
                 bad_scratch,
                 {:existing, canon_bad_target},
                 true
               )

      assert Session.working_folder(bad_session) == bad_scratch
      assert File.read!(Path.join(canon_bad_target, "proto.ex")) == "keep-both"
      assert File.read!(bad_proto) == "keep-both"

      # Case 4: missing record after post-rename recovers by re-saving previous folder so retry succeeds.
      retry_store_dir = Path.join(dir, "uncertain-retry-store")
      File.mkdir_p!(retry_store_dir)
      retry_id = "session-uncertain-retry-#{System.unique_integer([:positive])}"
      {:scratch, retry_scratch_dir} = retry_scratch = WorkingFolder.scratch(retry_id)
      on_exit(fn -> File.rm_rf(retry_scratch_dir) end)
      retry_proto = Path.join(retry_scratch_dir, "proto.ex")
      File.write!(retry_proto, "retry-after-recover")

      retry_record_path =
        Path.join(MingaAgent.SessionStore.sessions_dir(retry_store_dir), "#{retry_id}.json")

      {:ok, fault_fired_ref} = start_supervised({Agent, fn -> false end}, id: :fault_fired_ref)

      delete_once = fn ->
        if Agent.get_and_update(fault_fired_ref, fn fired -> {not fired, true} end) do
          File.rm!(retry_record_path)
          {:error, :after_rename}
        else
          :ok
        end
      end

      retry_session =
        start_session(
          session_id: retry_id,
          persist?: true,
          session_store_dir: retry_store_dir,
          session_store_fault_injector: %{after_session_snapshot_rename: delete_once},
          provider_opts: [working_folder: retry_scratch, project_root: retry_scratch_dir]
        )

      retry_target = Path.join(dir, "uncertain-retry-target")
      File.mkdir_p!(Path.join(retry_target, ".git"))
      {:ok, canon_retry_target} = Minga.Project.Root.canonical_path(retry_target)

      assert {:error, :after_rename} =
               ProjectMove.execute_move_io(
                 retry_session,
                 retry_scratch,
                 {:existing, canon_retry_target},
                 true
               )

      assert Session.working_folder(retry_session) == retry_scratch
      assert File.read!(retry_proto) == "retry-after-recover"
      refute File.exists?(Path.join(canon_retry_target, "proto.ex"))

      assert {:ok, ^canon_retry_target, false, true} =
               ProjectMove.execute_move_io(
                 retry_session,
                 retry_scratch,
                 {:existing, canon_retry_target},
                 true
               )

      assert Session.working_folder(retry_session) == {:project, canon_retry_target}
      assert File.read!(Path.join(canon_retry_target, "proto.ex")) == "retry-after-recover"
      refute File.exists?(retry_proto)
    end

    test "preserves destination and source files replaced or modified after staging", %{
      tmp_dir: dir
    } do
      session_id = "session-save-during-move-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)

      on_exit(fn ->
        if File.exists?(Path.join(scratch_dir, "b_ro_dir")),
          do: File.chmod(Path.join(scratch_dir, "b_ro_dir"), 0o700)

        File.rm_rf(scratch_dir)
      end)

      src_a = Path.join(scratch_dir, "a_file.txt")
      ro_dir = Path.join(scratch_dir, "b_ro_dir")
      src_z = Path.join(scratch_dir, "z_file.txt")
      File.mkdir_p!(ro_dir)
      ro_file = Path.join(ro_dir, "nested.txt")

      File.write!(src_a, "v1-a")
      File.write!(ro_file, "v1-ro")
      File.write!(src_z, "v1-z")
      File.chmod!(ro_dir, 0o555)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      # 1. Atomic save replaces staged dst a_file.txt and b_ro_dir/nested.txt before a mid-transfer rollback.
      dst_rollback = Path.join(dir, "replace-dst-rollback")
      File.mkdir_p!(dst_rollback)

      on_exit(fn ->
        if File.exists?(Path.join(dst_rollback, "b_ro_dir")),
          do: File.chmod(Path.join(dst_rollback, "b_ro_dir"), 0o700)
      end)

      replace_dst_then_fail = fn src, dst ->
        case Path.basename(dst) do
          "z_file.txt" ->
            dst_a = Path.join(dst_rollback, "a_file.txt")
            tmp_a = dst_a <> ".tmp"
            File.write!(tmp_a, "user-saved-a")
            File.rename!(tmp_a, dst_a)

            dst_ro = Path.join(dst_rollback, "b_ro_dir")
            File.chmod!(dst_ro, 0o700)
            dst_nested = Path.join(dst_ro, "nested.txt")
            tmp_nested = dst_nested <> ".tmp"
            File.write!(tmp_nested, "user-saved-nested")
            File.rename!(tmp_nested, dst_nested)
            File.chmod!(dst_ro, 0o555)

            {:error, :enospc}

          _other ->
            File.ln(src, dst)
        end
      end

      assert {:error, {:file_move_failed, _, :enospc}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, dst_rollback},
                 true,
                 link_fn: replace_dst_then_fail
               )

      assert File.read!(Path.join(dst_rollback, "a_file.txt")) == "user-saved-a"
      assert File.read!(Path.join(dst_rollback, "b_ro_dir/nested.txt")) == "user-saved-nested"
      {:ok, dst_ro_stat} = File.lstat(Path.join(dst_rollback, "b_ro_dir"))
      assert Bitwise.band(dst_ro_stat.mode, 0o777) == 0o555
      assert File.read!(src_a) == "v1-a"
      assert File.read!(src_z) == "v1-z"

      # 2. Atomic save replaces src a_file.txt during staging; commit boundary rejects move and rolls back staged copies while keeping newer src a_file.txt.
      dst_exdev = Path.join(dir, "replace-src-exdev")
      File.mkdir_p!(dst_exdev)
      {:ok, canon_exdev} = Minga.Project.Root.canonical_path(dst_exdev)

      on_exit(fn ->
        if File.exists?(Path.join(canon_exdev, "b_ro_dir")),
          do: File.chmod(Path.join(canon_exdev, "b_ro_dir"), 0o700)
      end)

      replace_src_on_z = fn tmp, dst ->
        if Path.basename(dst) == "z_file.txt" do
          tmp_src = src_a <> ".tmp"
          File.write!(tmp_src, "newer-source-never-copied")
          File.rename!(tmp_src, src_a)
        end

        File.ln(tmp, dst)
      end

      assert {:error, {:file_move_failed, ^src_a, :source_changed}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_exdev},
                 true,
                 link_fn: replace_src_on_z
               )

      assert Session.working_folder(session) == scratch
      refute File.exists?(Path.join(canon_exdev, "a_file.txt"))
      refute File.exists?(Path.join(canon_exdev, "z_file.txt"))
      assert File.read!(src_a) == "newer-source-never-copied"
      assert File.exists?(src_z)
      assert File.dir?(ro_dir)
    end

    test "preserves replacement file when hard-link destination is swapped before fingerprinting",
         %{tmp_dir: dir} do
      session_id = "session-swap-during-link-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "a_first.txt"), "first")
      File.write!(Path.join(scratch_dir, "b_swapped.txt"), "original")
      File.write!(Path.join(scratch_dir, "c_third.txt"), "third")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "swap-target")
      File.mkdir_p!(target_dir)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      swap_after_link = fn src, dst ->
        with :ok <- File.ln(src, dst) do
          if Path.basename(dst) == "b_swapped.txt" do
            tmp = dst <> ".replacement"
            File.write!(tmp, "external-replacement")
            File.rename!(tmp, dst)
          end

          :ok
        end
      end

      expected_dst = Path.join(canon_target, "b_swapped.txt")

      assert {:error, {:file_move_failed, _, {:destination_identity_mismatch, ^expected_dst}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 link_fn: swap_after_link
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(expected_dst) == "external-replacement"
      refute File.exists?(Path.join(canon_target, "a_first.txt"))
      refute File.exists?(Path.join(canon_target, "c_third.txt"))
      assert File.read!(Path.join(scratch_dir, "a_first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "b_swapped.txt")) == "original"
      assert File.read!(Path.join(scratch_dir, "c_third.txt")) == "third"
    end

    test "preserves source and reports incomplete transfer when staged destination disappears or changes before commit",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "incomplete-store")
      File.mkdir_p!(store_dir)
      target_dir = Path.join(dir, "incomplete-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      # Case 1: staged destination file deleted right before session commit.
      id_deleted = "session-dst-deleted-#{System.unique_integer([:positive])}"
      {:scratch, scratch_deleted} = folder_deleted = WorkingFolder.scratch(id_deleted)
      on_exit(fn -> File.rm_rf(scratch_deleted) end)

      src_keep = Path.join(scratch_deleted, "a_keep.txt")
      src_done = Path.join(scratch_deleted, "b_done.txt")
      File.write!(src_keep, "must-survive")
      File.write!(src_done, "moved-fine")

      delete_before_rename = fn
        :before_session_snapshot_rename ->
          _ = File.rm(Path.join(canon_target, "a_keep.txt"))
          :ok

        _other ->
          :ok
      end

      session_deleted =
        start_session(
          session_id: id_deleted,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: delete_before_rename,
          provider_opts: [working_folder: folder_deleted, project_root: scratch_deleted]
        )

      expected_dst_keep = Path.join(canon_target, "a_keep.txt")

      assert {:error, {:file_move_failed, ^src_keep, {:destination_changed, ^expected_dst_keep}}} =
               ProjectMove.execute_move_io(
                 session_deleted,
                 folder_deleted,
                 {:existing, canon_target},
                 true
               )

      assert Session.working_folder(session_deleted) == folder_deleted
      assert File.read!(src_keep) == "must-survive"
      assert File.read!(src_done) == "moved-fine"
      refute File.exists?(Path.join(canon_target, "b_done.txt"))
      assert File.dir?(scratch_deleted)

      # receive_event/2 still activates the committed project and publishes the warning when restore cannot run.
      incomplete_err = {:incomplete_transfer, canon_target, Enum.sort([src_keep, src_done])}

      state =
        make_state(dir)
        |> attach_session(id_deleted, session_deleted)
        |> ProjectMove.receive_event(
          {:moved, id_deleted, canon_target, :prompt, {:error, incomplete_err}}
        )

      assert state.workspace.file_tree.project_root == canon_target
      assert state.shell_runtime.state.notice.message == ProjectMove.format_error(incomplete_err)
      assert state.shell_runtime.state.notice.message =~ "kept 2 scratch entries"

      # Case 2: staged destination file atomically replaced before session commit restores scratch and keeps both files.
      target_replaced = Path.join(dir, "incomplete-replaced")
      File.mkdir_p!(Path.join(target_replaced, ".git"))
      {:ok, canon_replaced} = Minga.Project.Root.canonical_path(target_replaced)

      id_replaced = "session-dst-replaced-#{System.unique_integer([:positive])}"
      {:scratch, scratch_replaced} = folder_replaced = WorkingFolder.scratch(id_replaced)
      on_exit(fn -> File.rm_rf(scratch_replaced) end)

      src_replaced = Path.join(scratch_replaced, "a_replace.txt")
      File.write!(src_replaced, "original-scratch")

      replace_before_rename = fn
        :before_session_snapshot_rename ->
          dst = Path.join(canon_replaced, "a_replace.txt")

          if File.exists?(dst) and File.read!(dst) == "original-scratch" do
            tmp = dst <> ".tmp"
            File.write!(tmp, "external-edit")
            File.rename!(tmp, dst)
          end

          :ok

        _other ->
          :ok
      end

      session_replaced =
        start_session(
          session_id: id_replaced,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: replace_before_rename,
          provider_opts: [working_folder: folder_replaced, project_root: scratch_replaced]
        )

      expected_dst_replaced = Path.join(canon_replaced, "a_replace.txt")

      assert {:error,
              {:file_move_failed, ^src_replaced, {:destination_changed, ^expected_dst_replaced}}} =
               ProjectMove.execute_move_io(
                 session_replaced,
                 folder_replaced,
                 {:existing, canon_replaced},
                 true
               )

      assert Session.working_folder(session_replaced) == folder_replaced
      assert File.read!(src_replaced) == "original-scratch"
      assert File.read!(Path.join(canon_replaced, "a_replace.txt")) == "external-edit"
    end

    test "rollback preserves .git when repository config changes or new files appear after publish before rollback",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "git-rollback-store")
      File.mkdir_p!(store_dir)

      # Case 1: .git/config modified after publish and before session failure rollback.
      id_cfg = "session-git-cfg-#{System.unique_integer([:positive])}"
      {:scratch, scratch_cfg} = folder_cfg = WorkingFolder.scratch(id_cfg)
      on_exit(fn -> File.rm_rf(scratch_cfg) end)
      File.write!(Path.join(scratch_cfg, "a_first.txt"), "first")
      target_cfg = Path.join(dir, "git-modified-cfg/app")

      modify_git_config_and_fail = fn
        :before_session_snapshot_rename ->
          git_config = Path.join([target_cfg, ".git", "config"])
          File.write!(git_config, File.read!(git_config) <> "\n# concurrent change\n")
          {:error, :disk_full}

        _other ->
          :ok
      end

      session_cfg =
        start_session(
          session_id: id_cfg,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: modify_git_config_and_fail,
          provider_opts: [working_folder: folder_cfg, project_root: scratch_cfg]
        )

      assert {:error, :disk_full} =
               ProjectMove.execute_move_io(session_cfg, folder_cfg, {:create, target_cfg}, true)

      assert File.read!(Path.join(target_cfg, ".git/config")) =~ "# concurrent change"
      refute File.exists?(Path.join(target_cfg, "a_first.txt"))
      assert File.read!(Path.join(scratch_cfg, "a_first.txt")) == "first"

      # Case 2: new file added inside .git after publish preserves entire .git tree on rollback.
      id_add = "session-git-add-#{System.unique_integer([:positive])}"
      {:scratch, scratch_add} = folder_add = WorkingFolder.scratch(id_add)
      on_exit(fn -> File.rm_rf(scratch_add) end)
      File.write!(Path.join(scratch_add, "a_first.txt"), "first")
      target_add = Path.join(dir, "git-added-file/app")

      add_git_file_and_fail = fn
        :before_session_snapshot_rename ->
          File.write!(Path.join([target_add, ".git", "keep-file"]), "keep-me\n")
          {:error, :disk_full}

        _other ->
          :ok
      end

      session_add =
        start_session(
          session_id: id_add,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: add_git_file_and_fail,
          provider_opts: [working_folder: folder_add, project_root: scratch_add]
        )

      assert {:error, :disk_full} =
               ProjectMove.execute_move_io(session_add, folder_add, {:create, target_add}, true)

      assert File.exists?(Path.join(target_add, ".git/HEAD"))
      assert File.exists?(Path.join(target_add, ".git/config"))
      assert File.read!(Path.join(target_add, ".git/keep-file")) == "keep-me\n"
      refute File.exists?(Path.join(target_add, "a_first.txt"))
    end

    test "re-verifies staged set before session commit and reports unlink failures as retained paths",
         %{tmp_dir: dir} do
      # Case 1: staged file removed before Session.change_working_folder refuses commit and rolls back siblings.
      id_pre = "session-precommit-#{System.unique_integer([:positive])}"
      {:scratch, scratch_pre} = folder_pre = WorkingFolder.scratch(id_pre)
      on_exit(fn -> File.rm_rf(scratch_pre) end)
      File.write!(Path.join(scratch_pre, "a_first.txt"), "first")
      File.write!(Path.join(scratch_pre, "b_second.txt"), "second")

      target_pre = Path.join(dir, "precommit-target")
      File.mkdir_p!(target_pre)
      {:ok, canon_pre} = Minga.Project.Root.canonical_path(target_pre)

      session_pre =
        start_session(
          session_id: id_pre,
          provider_opts: [working_folder: folder_pre, project_root: scratch_pre]
        )

      delete_first_on_second = fn tmp, dst ->
        result = File.ln(tmp, dst)

        if Path.basename(dst) == "b_second.txt" do
          File.rm!(Path.join(canon_pre, "a_first.txt"))
        end

        result
      end

      expected_a = Path.join(canon_pre, "a_first.txt")

      assert {:error, {:file_move_failed, _, {:destination_changed, ^expected_a}}} =
               ProjectMove.execute_move_io(
                 session_pre,
                 folder_pre,
                 {:existing, canon_pre},
                 true,
                 link_fn: delete_first_on_second
               )

      assert Session.working_folder(session_pre) == folder_pre
      assert File.read!(Path.join(scratch_pre, "a_first.txt")) == "first"
      assert File.read!(Path.join(scratch_pre, "b_second.txt")) == "second"
      refute File.exists?(Path.join(canon_pre, "b_second.txt"))

      # Case 2: unlink failure during post-commit source cleanup reports retained path.
      store_dir = Path.join(dir, "unlink-fail-store")
      File.mkdir_p!(store_dir)
      id_unlink = "session-unlink-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_unlink} = folder_unlink = WorkingFolder.scratch(id_unlink)

      on_exit(fn ->
        if File.exists?(scratch_unlink), do: File.chmod(scratch_unlink, 0o700)
        File.rm_rf(scratch_unlink)
      end)

      src_locked = Path.join(scratch_unlink, "locked.txt")
      File.write!(src_locked, "still-here")

      target_unlink = Path.join(dir, "unlink-fail-target")
      File.mkdir_p!(Path.join(target_unlink, ".git"))
      {:ok, canon_unlink} = Minga.Project.Root.canonical_path(target_unlink)

      lock_scratch_before_rename = fn
        :before_session_snapshot_rename ->
          File.chmod!(scratch_unlink, 0o555)
          :ok

        _other ->
          :ok
      end

      session_unlink =
        start_session(
          session_id: id_unlink,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: lock_scratch_before_rename,
          provider_opts: [working_folder: folder_unlink, project_root: scratch_unlink]
        )

      assert {:error, {:file_move_failed, ^src_locked, {:cleanup_failed, :eacces}}} =
               ProjectMove.execute_move_io(
                 session_unlink,
                 folder_unlink,
                 {:existing, canon_unlink},
                 true
               )

      assert Session.working_folder(session_unlink) == folder_unlink
      assert File.read!(src_locked) == "still-here"
      refute File.exists?(Path.join(canon_unlink, "locked.txt"))
    end

    test "commit boundary rejects source edits and children added to empty staged dirs during provider startup",
         %{tmp_dir: dir} do
      defmodule StartupHookProvider do
        @behaviour MingaAgent.Provider

        @impl true
        def start_link(opts) do
          if is_function(opts[:on_startup], 1), do: opts[:on_startup].(opts[:working_folder])
          Minga.Test.StubProvider.start_link(opts)
        end

        @impl true
        defdelegate send_prompt(pid, content), to: Minga.Test.StubProvider

        @impl true
        defdelegate abort(pid), to: Minga.Test.StubProvider

        @impl true
        defdelegate get_state(pid), to: Minga.Test.StubProvider

        @impl true
        defdelegate get_messages(pid), to: Minga.Test.StubProvider

        @impl true
        defdelegate set_model(pid, model), to: Minga.Test.StubProvider

        @impl true
        defdelegate respond_to_approval(pid, id, decision), to: Minga.Test.StubProvider

        @impl true
        defdelegate new_session(pid), to: Minga.Test.StubProvider
      end

      # Case 1: same-name source file edited during provider startup.
      id_edit = "session-startup-edit-#{System.unique_integer([:positive])}"
      {:scratch, scratch_edit} = folder_edit = WorkingFolder.scratch(id_edit)
      on_exit(fn -> File.rm_rf(scratch_edit) end)
      src_edit = Path.join(scratch_edit, "notes.txt")
      File.write!(src_edit, "v1")

      target_edit = Path.join(dir, "startup-edit-target")
      File.mkdir_p!(Path.join(target_edit, ".git"))
      {:ok, canon_edit} = Minga.Project.Root.canonical_path(target_edit)

      session_edit =
        start_session(
          session_id: id_edit,
          provider: StartupHookProvider,
          provider_opts: [
            working_folder: folder_edit,
            project_root: scratch_edit,
            on_startup: fn
              {:project, ^canon_edit} -> File.write!(src_edit, "v2-during-startup")
              _ -> :ok
            end
          ]
        )

      assert {:error, {:file_move_failed, ^src_edit, :source_changed}} =
               ProjectMove.execute_move_io(
                 session_edit,
                 folder_edit,
                 {:existing, canon_edit},
                 true
               )

      assert Session.working_folder(session_edit) == folder_edit
      assert File.read!(src_edit) == "v2-during-startup"
      refute File.exists?(Path.join(canon_edit, "notes.txt"))

      # Case 2: child added inside an empty staged directory during provider startup.
      id_empty = "session-startup-empty-#{System.unique_integer([:positive])}"
      {:scratch, scratch_empty} = folder_empty = WorkingFolder.scratch(id_empty)
      on_exit(fn -> File.rm_rf(scratch_empty) end)
      empty_sub = Path.join(scratch_empty, "empty_sub")
      File.mkdir_p!(empty_sub)
      late_nested = Path.join(empty_sub, "late.txt")

      target_empty = Path.join(dir, "startup-empty-target")
      File.mkdir_p!(Path.join(target_empty, ".git"))
      {:ok, canon_empty} = Minga.Project.Root.canonical_path(target_empty)

      session_empty =
        start_session(
          session_id: id_empty,
          provider: StartupHookProvider,
          provider_opts: [
            working_folder: folder_empty,
            project_root: scratch_empty,
            on_startup: fn
              {:project, ^canon_empty} -> File.write!(late_nested, "added-in-empty-dir")
              _ -> :ok
            end
          ]
        )

      assert {:error, {:file_move_failed, ^late_nested, :source_changed}} =
               ProjectMove.execute_move_io(
                 session_empty,
                 folder_empty,
                 {:existing, canon_empty},
                 true
               )

      assert Session.working_folder(session_empty) == folder_empty
      assert File.read!(late_nested) == "added-in-empty-dir"
      refute File.exists?(Path.join(canon_empty, "empty_sub"))
    end

    test "refuses move before committing when scratch root is readable but not writable",
         %{tmp_dir: dir} do
      session_id = "session-ro-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)

      on_exit(fn ->
        if File.exists?(scratch_dir), do: File.chmod(scratch_dir, 0o700)
        File.rm_rf(scratch_dir)
      end)

      src_file = Path.join(scratch_dir, "keep.txt")
      File.write!(src_file, "stay-in-scratch")
      File.chmod!(scratch_dir, 0o500)

      case File.stat(scratch_dir) do
        {:ok, %File.Stat{access: :read_write}} ->
          # Running as root bypasses POSIX directory write checks.
          assert true

        {:ok, %File.Stat{}} ->
          target_dir = Path.join(dir, "ro-scratch-target")
          File.mkdir_p!(Path.join(target_dir, ".git"))
          {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

          session =
            start_session(
              session_id: session_id,
              provider_opts: [working_folder: scratch, project_root: scratch_dir]
            )

          assert {:error, {:file_move_failed, ^scratch_dir, :eacces}} =
                   ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

          assert Session.working_folder(session) == scratch
          assert File.read!(src_file) == "stay-in-scratch"
          refute File.exists?(Path.join(canon_target, "keep.txt"))
      end
    end

    test "same-volume staging creates independent copies so editing destination does not mutate scratch",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "independent-copy-store")
      File.mkdir_p!(store_dir)
      session_id = "session-indep-copy-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_file = Path.join(scratch_dir, "notes.txt")
      File.write!(src_file, "original-content")
      {:ok, src_stat} = File.lstat(src_file)

      target_dir = Path.join(dir, "independent-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)
      dst_file = Path.join(canon_target, "notes.txt")
      test_pid = self()

      mutate_dst_in_place_and_fail = fn
        :before_session_snapshot_rename ->
          {:ok, dst_stat} = File.lstat(dst_file)

          send(
            test_pid,
            {:same_inode?,
             Minga.Core.FileIdentity.from_stat(src_stat) ==
               Minga.Core.FileIdentity.from_stat(dst_stat)}
          )

          File.write!(dst_file, "edited-in-place")
          {:error, :disk_full}

        _other ->
          :ok
      end

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: mutate_dst_in_place_and_fail,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert {:error, :disk_full} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

      assert_receive {:same_inode?, false}
      assert File.read!(src_file) == "original-content"
      assert File.read!(dst_file) == "edited-in-place"
    end

    test "fails transfer before session commit when directory sync fails", %{tmp_dir: dir} do
      session_id = "session-sync-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_file = Path.join(scratch_dir, "important.txt")
      File.write!(src_file, "keep-safe")

      target_dir = Path.join(dir, "sync-fail-target")
      File.mkdir_p!(target_dir)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      # Existing target: sync failure after staging rolls back staged entries and does not move session.
      {:ok, target_sync_calls} = Agent.start_link(fn -> 0 end)

      failing_sync = fn path ->
        if path == canon_target do
          count = Agent.get_and_update(target_sync_calls, fn n -> {n + 1, n + 1} end)
          if count >= 2, do: {:error, :eio}, else: :ok
        else
          :ok
        end
      end

      assert {:error, {:file_move_failed, ^canon_target, {:sync_failed, :eio}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 sync_dir_fn: failing_sync
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(src_file) == "keep-safe"
      refute File.exists?(Path.join(canon_target, "important.txt"))

      # New target: post-rename parent sync failure rolls back the published directory and keeps scratch intact.
      new_target = Path.join(dir, "sync-new-parent/app")
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      canon_new_parent = Path.join(canon_dir, "sync-new-parent")
      canon_new_app = Path.join(canon_new_parent, "app")
      {:ok, parent_calls} = Agent.start_link(fn -> 0 end)

      fail_parent_after_rename = fn path ->
        if path == canon_new_parent do
          count = Agent.get_and_update(parent_calls, fn n -> {n + 1, n + 1} end)
          if count >= 3, do: {:error, :eio}, else: :ok
        else
          :ok
        end
      end

      assert {:error, {:file_move_failed, ^canon_new_app, {:sync_failed, :eio}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 sync_dir_fn: fail_parent_after_rename
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(src_file) == "keep-safe"
      refute File.exists?(new_target)
    end

    test "correlates timeout status by request ref and keeps both copies when superseded by another move",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "correlated-store")
      File.mkdir_p!(store_dir)
      session_id = "session-correlated-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end")

      target_a = Path.join(dir, "target-a")
      target_b = Path.join(dir, "target-b")
      File.mkdir_p!(Path.join(target_a, ".git"))
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      ref_a = make_ref()
      ref_b = make_ref()

      assert :ok = Session.change_working_folder(session, {:project, canon_a}, 5_000, ref_a)
      assert :committed = Session.working_folder_commit_status(session, ref_a)

      assert :ok = Session.change_working_folder(session, {:project, canon_b}, 5_000, ref_b)
      assert :unknown = Session.working_folder_commit_status(session, ref_a)
      assert :committed = Session.working_folder_commit_status(session, ref_b)

      # Verify execute_move_io keeps both copies intact when working_folder_commit_status returns :unknown.
      session_id_unknown = "session-correlated-unknown-#{System.unique_integer([:positive])}"
      {:scratch, scratch_unknown} = folder_unknown = WorkingFolder.scratch(session_id_unknown)
      on_exit(fn -> File.rm_rf(scratch_unknown) end)
      unknown_proto = Path.join(scratch_unknown, "proto.ex")
      File.write!(unknown_proto, "keep-both-copies")

      target_unknown = Path.join(dir, "unknown-target")
      File.mkdir_p!(Path.join(target_unknown, ".git"))
      {:ok, canon_unknown} = Minga.Project.Root.canonical_path(target_unknown)

      test_pid = self()

      superseded_session =
        spawn_link(fn ->
          receive do
            {:"$gen_call", _from_timeout,
             {:change_working_folder, _folder, ref, _pre_commit_check}} ->
              send(test_pid, {:timed_out_ref, ref})

              receive do
                {:"$gen_call", from_status, {:working_folder_commit_status, ^ref}} ->
                  GenServer.reply(from_status, :unknown)
              end
          end
        end)

      assert {:error, {:working_folder_commit_uncertain, {:timeout, _}}} =
               ProjectMove.execute_move_io(
                 superseded_session,
                 folder_unknown,
                 {:existing, canon_unknown},
                 true,
                 session_timeout: 30,
                 resolve_timeout: 5_000
               )

      assert_receive {:timed_out_ref, timed_out_ref} when is_reference(timed_out_ref)
      assert File.read!(Path.join(canon_unknown, "proto.ex")) == "keep-both-copies"
      assert File.read!(unknown_proto) == "keep-both-copies"
    end

    test "falls back to exclusive in-place copy when publish link returns :enotsup without replacing existing entries",
         %{tmp_dir: dir} do
      session_id = "session-enotsup-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      secret = Path.join(scratch_dir, "secret.txt")
      File.write!(secret, "private-data")
      File.chmod!(secret, 0o600)

      script = Path.join(scratch_dir, "run.sh")
      File.write!(script, "#!/bin/sh\necho ok\n")
      File.chmod!(script, 0o755)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      enotsup_link = fn _tmp, _dst -> {:error, :enotsup} end

      # 1. Refuses to replace a dangling symlink appearing after preflight.
      collision_dir = Path.join(dir, "enotsup-collision")
      File.mkdir_p!(collision_dir)
      {:ok, canon_collision} = Minga.Project.Root.canonical_path(collision_dir)
      dangling_dst = Path.join(canon_collision, "secret.txt")

      race_enotsup = fn _tmp, dst ->
        if Path.basename(dst) == "secret.txt" do
          File.ln_s!("/nonexistent/target", dst)
        end

        {:error, :enotsup}
      end

      assert {:error, {:collision, ^dangling_dst}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_collision},
                 true,
                 link_fn: race_enotsup
               )

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling_dst)
      assert Session.working_folder(session) == scratch
      assert File.read!(secret) == "private-data"

      # 2. Succeeds cleanly via exclusive in-place copy preserving contents and modes.
      target_dir = Path.join(dir, "enotsup-target")
      File.mkdir_p!(target_dir)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 link_fn: enotsup_link
               )

      copied_secret = Path.join(canon_target, "secret.txt")
      copied_script = Path.join(canon_target, "run.sh")
      assert File.read!(copied_secret) == "private-data"
      assert File.read!(copied_script) == "#!/bin/sh\necho ok\n"
      {:ok, secret_stat} = File.lstat(copied_secret)
      {:ok, script_stat} = File.lstat(copied_script)
      assert Bitwise.band(secret_stat.mode, 0o777) == 0o600
      assert Bitwise.band(script_stat.mode, 0o777) == 0o755
      refute File.exists?(scratch_dir)

      # 3. Source change during :enotsup fallback never leaves a colliding destination file behind.
      id_preserve = "session-enotsup-preserve-#{System.unique_integer([:positive])}"
      {:scratch, scratch_preserve} = folder_preserve = WorkingFolder.scratch(id_preserve)
      on_exit(fn -> File.rm_rf(scratch_preserve) end)
      src_mutated = Path.join(scratch_preserve, "edited.txt")
      File.write!(src_mutated, "v1")

      preserve_target = Path.join(dir, "enotsup-preserve-target")
      File.mkdir_p!(preserve_target)
      {:ok, canon_preserve} = Minga.Project.Root.canonical_path(preserve_target)

      session_preserve =
        start_session(
          session_id: id_preserve,
          provider_opts: [working_folder: folder_preserve, project_root: scratch_preserve]
        )

      mutate_src_then_enotsup = fn _tmp, _dst ->
        File.write!(src_mutated, "v2-same-inode-edit")
        {:error, :enotsup}
      end

      assert {:error, {:file_move_failed, ^src_mutated, :source_changed}} =
               ProjectMove.execute_move_io(
                 session_preserve,
                 folder_preserve,
                 {:existing, canon_preserve},
                 true,
                 link_fn: mutate_src_then_enotsup
               )

      assert Session.working_folder(session_preserve) == folder_preserve
      assert File.read!(src_mutated) == "v2-same-inode-edit"
      refute File.exists?(Path.join(canon_preserve, "edited.txt"))

      assert {:ok, ^canon_preserve, false, true} =
               ProjectMove.execute_move_io(
                 session_preserve,
                 folder_preserve,
                 {:existing, canon_preserve},
                 true,
                 link_fn: enotsup_link
               )

      assert File.read!(Path.join(canon_preserve, "edited.txt")) == "v2-same-inode-edit"
      refute File.exists?(scratch_preserve)
    end

    test "newly created target reports collision when a dangling symlink or file appears at target path before rename",
         %{tmp_dir: dir} do
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)

      for {label, create_race} <- [
            {"dangling", fn path -> File.ln_s!("/missing/target", path) end},
            {"file", fn path -> File.write!(path, "race-file") end}
          ] do
        session_id = "session-enotdir-#{label}-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)
        File.write!(Path.join(scratch_dir, "proto.ex"), "proto")

        session =
          start_session(
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        new_target = Path.join(dir, "enotdir-#{label}")
        canon_target = Path.join(canon_dir, "enotdir-#{label}")

        race_before_rename = fn tmp, dst ->
          create_race.(new_target)
          File.ln(tmp, dst)
        end

        assert {:error, {:collision, ^canon_target}} =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:create, new_target},
                   true,
                   link_fn: race_before_rename
                 )

        assert Session.working_folder(session) == scratch
        assert File.read!(Path.join(scratch_dir, "proto.ex")) == "proto"
        assert {:ok, _stat} = File.lstat(new_target)
      end
    end

    test "newly created target refuses to replace a concurrently created empty directory and preserves its identity and mode",
         %{tmp_dir: dir} do
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      session_id = "session-empty-dir-race-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "proto.ex"), "proto")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      new_target = Path.join(dir, "empty-dir-race")
      canon_target = Path.join(canon_dir, "empty-dir-race")
      test_pid = self()

      create_empty_target = fn tmp, dst ->
        File.mkdir!(new_target)
        File.chmod!(new_target, 0o711)
        {:ok, stat} = File.lstat(new_target)
        send(test_pid, {:race_dir_id, Minga.Core.FileIdentity.from_stat(stat)})
        File.ln(tmp, dst)
      end

      assert {:error, {:collision, ^canon_target}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 link_fn: create_empty_target
               )

      assert_receive {:race_dir_id, race_dir_id}
      {:ok, after_stat} = File.lstat(new_target)
      assert Minga.Core.FileIdentity.from_stat(after_stat) == race_dir_id
      assert Bitwise.band(after_stat.mode, 0o777) == 0o711
      assert File.ls!(new_target) == []
      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "proto.ex")) == "proto"
    end

    test "detects newly added scratch files at the commit boundary and during post-commit cleanup",
         %{tmp_dir: dir} do
      # Case 1: file added to scratch before persistence refuses commit and rolls back staged files.
      id_before = "session-late-before-#{System.unique_integer([:positive])}"
      {:scratch, scratch_before} = folder_before = WorkingFolder.scratch(id_before)
      on_exit(fn -> File.rm_rf(scratch_before) end)
      File.write!(Path.join(scratch_before, "a_first.txt"), "first")
      late_before = Path.join(scratch_before, "z_late.txt")

      target_before = Path.join(dir, "late-before-target")
      File.mkdir_p!(target_before)
      {:ok, canon_before} = Minga.Project.Root.canonical_path(target_before)

      session_before =
        start_session(
          session_id: id_before,
          provider_opts: [working_folder: folder_before, project_root: scratch_before]
        )

      add_late_during_stage = fn tmp, dst ->
        result = File.ln(tmp, dst)
        File.write!(late_before, "added-late")
        result
      end

      assert {:error, {:file_move_failed, ^late_before, :source_changed}} =
               ProjectMove.execute_move_io(
                 session_before,
                 folder_before,
                 {:existing, canon_before},
                 true,
                 link_fn: add_late_during_stage
               )

      assert Session.working_folder(session_before) == folder_before
      assert File.read!(Path.join(scratch_before, "a_first.txt")) == "first"
      assert File.read!(late_before) == "added-late"
      refute File.exists?(Path.join(canon_before, "a_first.txt"))

      # Case 2: file added to scratch during snapshot rename restores scratch and the complete source set.
      store_dir = Path.join(dir, "late-after-store")
      File.mkdir_p!(store_dir)
      id_after = "session-late-after-#{System.unique_integer([:positive])}"
      {:scratch, scratch_after} = folder_after = WorkingFolder.scratch(id_after)
      on_exit(fn -> File.rm_rf(scratch_after) end)
      File.write!(Path.join(scratch_after, "a_first.txt"), "first")
      late_after = Path.join(scratch_after, "z_late_after.txt")

      target_after = Path.join(dir, "late-after-target")
      File.mkdir_p!(Path.join(target_after, ".git"))
      {:ok, canon_after} = Minga.Project.Root.canonical_path(target_after)

      add_late_before_rename = fn
        :before_session_snapshot_rename ->
          File.write!(late_after, "appeared-during-rename")
          :ok

        _other ->
          :ok
      end

      session_after =
        start_session(
          session_id: id_after,
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: add_late_before_rename,
          provider_opts: [working_folder: folder_after, project_root: scratch_after]
        )

      assert {:error, {:file_move_failed, ^late_after, {:cleanup_failed, :source_changed}}} =
               ProjectMove.execute_move_io(
                 session_after,
                 folder_after,
                 {:existing, canon_after},
                 true
               )

      assert Session.working_folder(session_after) == folder_after
      assert File.read!(Path.join(scratch_after, "a_first.txt")) == "first"
      assert File.read!(late_after) == "appeared-during-rename"
      refute File.exists?(Path.join(canon_after, "a_first.txt"))
      assert File.dir?(scratch_after)
    end

    test "reversible retirement handles partial delete failures, restore conflicts, and 0o555 directory modes",
         %{tmp_dir: dir} do
      # Case 1: missing destination copy before deletion restores the full source set and rolls back session.
      id_del = "session-retire-del-#{System.unique_integer([:positive])}"
      {:scratch, scratch_del} = folder_del = WorkingFolder.scratch(id_del)
      on_exit(fn -> File.rm_rf(scratch_del) end)
      src_a_del = Path.join(scratch_del, "a_ok.txt")
      src_b_del = Path.join(scratch_del, "b_keep.txt")
      File.write!(src_a_del, "ok-content")
      File.write!(src_b_del, "keep-content")

      target_del = Path.join(dir, "retire-del-target")
      File.mkdir_p!(Path.join(target_del, ".git"))
      {:ok, canon_del} = Minga.Project.Root.canonical_path(target_del)
      dst_b_del = Path.join(canon_del, "b_keep.txt")

      session_del =
        start_session(
          session_id: id_del,
          provider_opts: [working_folder: folder_del, project_root: scratch_del]
        )

      test_pid = self()

      delete_dst_before_retire_rm = fn
        :before_delete_retired, retire_dir ->
          send(test_pid, {:retire_dir_del, retire_dir})
          File.rm!(dst_b_del)
          :ok

        _stage, _retire_dir ->
          :ok
      end

      assert {:error, {:file_move_failed, ^src_b_del, {:destination_changed, ^dst_b_del}}} =
               ProjectMove.execute_move_io(
                 session_del,
                 folder_del,
                 {:existing, canon_del},
                 true,
                 retirement_hook_fn: delete_dst_before_retire_rm
               )

      assert_receive {:retire_dir_del, retire_dir_del}
      refute File.exists?(retire_dir_del)
      assert Session.working_folder(session_del) == folder_del
      assert File.read!(src_a_del) == "ok-content"
      assert File.read!(src_b_del) == "keep-content"
      refute File.exists?(Path.join(canon_del, "a_ok.txt"))

      # Case 2: successful restore restores 0o555 directory mode and leaves no retirement dir behind.
      id_ok = "session-retire-restore-ok-#{System.unique_integer([:positive])}"
      {:scratch, scratch_ok} = folder_ok = WorkingFolder.scratch(id_ok)

      on_exit(fn ->
        if File.exists?(Path.join(scratch_ok, "ro_sub")),
          do: File.chmod(Path.join(scratch_ok, "ro_sub"), 0o700)

        File.rm_rf(scratch_ok)
      end)

      ro_ok = Path.join(scratch_ok, "ro_sub")
      File.mkdir_p!(ro_ok)
      File.write!(Path.join(ro_ok, "nested.txt"), "nested-ok")
      File.chmod!(ro_ok, 0o555)
      late_ok = Path.join(scratch_ok, "late.txt")

      target_ok = Path.join(dir, "retire-restore-ok-target")
      File.mkdir_p!(Path.join(target_ok, ".git"))
      {:ok, canon_ok} = Minga.Project.Root.canonical_path(target_ok)

      on_exit(fn ->
        target_ro_ok = Path.join(target_ok, "ro_sub")
        if File.exists?(target_ro_ok), do: File.chmod(target_ro_ok, 0o700)
      end)

      session_ok =
        start_session(
          session_id: id_ok,
          provider_opts: [working_folder: folder_ok, project_root: scratch_ok]
        )

      trigger_restore_ok = fn
        :after_retire, retire_dir ->
          send(test_pid, {:retire_dir_ok, retire_dir})
          File.write!(late_ok, "appeared-after-retire")
          :ok

        _stage, _retire_dir ->
          :ok
      end

      assert {:error, {:file_move_failed, ^late_ok, {:cleanup_failed, :source_changed}}} =
               ProjectMove.execute_move_io(
                 session_ok,
                 folder_ok,
                 {:existing, canon_ok},
                 true,
                 retirement_hook_fn: trigger_restore_ok
               )

      assert_receive {:retire_dir_ok, retire_dir_ok}
      refute File.exists?(retire_dir_ok)
      assert Session.working_folder(session_ok) == folder_ok
      assert File.read!(Path.join(ro_ok, "nested.txt")) == "nested-ok"
      {:ok, ro_ok_stat} = File.lstat(ro_ok)
      assert Bitwise.band(ro_ok_stat.mode, 0o777) == 0o555
      refute File.exists?(Path.join(canon_ok, "ro_sub"))

      # Case 3: restore conflict keeps empty conflicting dir, restores 0o555 on retired dir, and reports retired_path.
      id_conflict = "session-retire-conflict-#{System.unique_integer([:positive])}"
      {:scratch, scratch_conflict} = folder_conflict = WorkingFolder.scratch(id_conflict)

      on_exit(fn ->
        if File.exists?(Path.join(scratch_conflict, "ro_sub")),
          do: File.chmod(Path.join(scratch_conflict, "ro_sub"), 0o700)

        File.rm_rf(scratch_conflict)
      end)

      ro_conflict = Path.join(scratch_conflict, "ro_sub")
      File.mkdir_p!(ro_conflict)
      File.write!(Path.join(ro_conflict, "nested.txt"), "keep-in-retire")
      File.chmod!(ro_conflict, 0o555)
      late_conflict = Path.join(scratch_conflict, "late.txt")

      target_conflict = Path.join(dir, "retire-conflict-target")
      File.mkdir_p!(Path.join(target_conflict, ".git"))
      {:ok, canon_conflict} = Minga.Project.Root.canonical_path(target_conflict)

      on_exit(fn ->
        target_ro_conflict = Path.join(target_conflict, "ro_sub")
        if File.exists?(target_ro_conflict), do: File.chmod(target_ro_conflict, 0o700)
      end)

      session_conflict =
        start_session(
          session_id: id_conflict,
          provider_opts: [working_folder: folder_conflict, project_root: scratch_conflict]
        )

      trigger_restore_conflict = fn
        :after_retire, retire_dir ->
          send(test_pid, {:retire_dir_conflict, retire_dir})
          File.write!(late_conflict, "late")
          File.mkdir!(ro_conflict)
          File.chmod!(ro_conflict, 0o711)
          {:ok, stat} = File.lstat(ro_conflict)
          send(test_pid, {:conflict_dir_id, Minga.Core.FileIdentity.from_stat(stat)})
          :ok

        _stage, _retire_dir ->
          :ok
      end

      assert {:error, {:incomplete_transfer, ^canon_conflict, [unrestored_retired]}} =
               ProjectMove.execute_move_io(
                 session_conflict,
                 folder_conflict,
                 {:existing, canon_conflict},
                 true,
                 retirement_hook_fn: trigger_restore_conflict
               )

      assert_receive {:retire_dir_conflict, retire_dir_conflict}
      assert_receive {:conflict_dir_id, conflict_dir_id}

      on_exit(fn ->
        if File.exists?(unrestored_retired), do: File.chmod(unrestored_retired, 0o700)
        File.rm_rf(retire_dir_conflict)
      end)

      assert unrestored_retired == Path.join(retire_dir_conflict, "ro_sub")
      assert File.read!(Path.join(unrestored_retired, "nested.txt")) == "keep-in-retire"
      {:ok, retired_stat} = File.lstat(unrestored_retired)
      assert Bitwise.band(retired_stat.mode, 0o777) == 0o555
      {:ok, conflict_stat} = File.lstat(ro_conflict)
      assert Minga.Core.FileIdentity.from_stat(conflict_stat) == conflict_dir_id
      assert Bitwise.band(conflict_stat.mode, 0o777) == 0o711
      assert File.ls!(ro_conflict) == []

      # Case 4: late unlink failure after one retired entry is deleted finishes move and keeps leftover.
      id_late = "session-retire-late-unlink-#{System.unique_integer([:positive])}"
      {:scratch, scratch_late} = folder_late = WorkingFolder.scratch(id_late)
      on_exit(fn -> File.rm_rf(scratch_late) end)
      File.write!(Path.join(scratch_late, "a_deleted.txt"), "moved-a")
      File.write!(Path.join(scratch_late, "b_stuck.txt"), "moved-b")

      target_late = Path.join(dir, "retire-late-unlink-target")
      File.mkdir_p!(Path.join(target_late, ".git"))
      {:ok, canon_late} = Minga.Project.Root.canonical_path(target_late)

      session_late =
        start_session(
          session_id: id_late,
          provider_opts: [working_folder: folder_late, project_root: scratch_late]
        )

      record_retire_dir = fn
        :before_delete_retired, retire_dir ->
          send(test_pid, {:retire_dir_late, retire_dir})
          :ok

        _stage, _retire_dir ->
          :ok
      end

      fail_second_rm = fn path ->
        if Path.basename(path) == "b_stuck.txt", do: {:error, :eio}, else: File.rm(path)
      end

      assert {:ok, ^canon_late, false, true} =
               ProjectMove.execute_move_io(
                 session_late,
                 folder_late,
                 {:existing, canon_late},
                 true,
                 retirement_hook_fn: record_retire_dir,
                 retire_rm_fn: fail_second_rm
               )

      assert_receive {:retire_dir_late, retire_dir_late}
      on_exit(fn -> File.rm_rf(retire_dir_late) end)
      assert Session.working_folder(session_late) == {:project, canon_late}
      assert File.read!(Path.join(canon_late, "a_deleted.txt")) == "moved-a"
      assert File.read!(Path.join(canon_late, "b_stuck.txt")) == "moved-b"
      refute File.exists?(scratch_late)
      assert File.read!(Path.join(retire_dir_late, "b_stuck.txt")) == "moved-b"
      refute File.exists?(Path.join(retire_dir_late, "a_deleted.txt"))
    end

    test "Session pre-commit check and conditional rollback protect working folder transitions",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "session-boundary-store")
      File.mkdir_p!(store_dir)
      target_a = Path.join(dir, "boundary-a")
      target_b = Path.join(dir, "boundary-b")
      File.mkdir_p!(Path.join(target_a, ".git"))
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      session_id = "session-boundary-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          persist?: true,
          session_store_dir: store_dir,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      # Failing pre_commit_check refuses before persistence and restores original folder.
      ref_fail = make_ref()

      assert {:error, :staged_missing} =
               Session.change_working_folder(
                 session,
                 {:project, canon_a},
                 5_000,
                 ref_fail,
                 fn -> {:error, :staged_missing} end
               )

      assert Session.working_folder(session) == scratch
      assert :failed = Session.working_folder_commit_status(session, ref_fail)

      # Conditional rollback restores scratch only when the expected ref is still current.
      ref_a = make_ref()
      assert :ok = Session.change_working_folder(session, {:project, canon_a}, 5_000, ref_a)
      assert Session.working_folder(session) == {:project, canon_a}

      ref_b = make_ref()
      assert :ok = Session.change_working_folder(session, {:project, canon_b}, 5_000, ref_b)

      assert {:error, :superseded} =
               Session.rollback_working_folder_if_current(session, ref_a, scratch)

      assert Session.working_folder(session) == {:project, canon_b}

      assert :ok = Session.rollback_working_folder_if_current(session, ref_b, scratch)
      assert Session.working_folder(session) == scratch
    end

    test "preserves private permissions during directory and cross-volume file staging",
         %{tmp_dir: dir} do
      session_id = "session-private-perms-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      secret_dir = Path.join(scratch_dir, "secret_dir")
      File.mkdir_p!(secret_dir)
      secret_child = Path.join(secret_dir, "token.txt")
      File.write!(secret_child, "top-secret-token")
      File.chmod!(secret_child, 0o600)
      File.chmod!(secret_dir, 0o700)

      secret_large = Path.join(scratch_dir, "secret.bin")
      File.write!(secret_large, :binary.copy(<<0xAA>>, 2_000_000))
      File.chmod!(secret_large, 0o600)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "private-target")
      File.mkdir_p!(target_dir)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      dst_secret_dir = Path.join(canon_target, "secret_dir")
      dst_secret_large = Path.join(canon_target, "secret.bin")
      test_pid = self()

      observe_dir_mode = fn tmp, dst ->
        if Path.basename(dst) == "token.txt" do
          {:ok, stat} = File.lstat(dst_secret_dir)
          send(test_pid, {:staged_dir_mode, Bitwise.band(stat.mode, 0o777)})
        end

        File.ln(tmp, dst)
      end

      watcher =
        Task.async(fn ->
          poll_mode = fn poll_mode, seen_any ->
            seen_any =
              case File.lstat(dst_secret_large) do
                {:ok, stat} ->
                  mode = Bitwise.band(stat.mode, 0o777)
                  assert Bitwise.band(mode, 0o077) == 0
                  true

                {:error, :enoent} ->
                  seen_any
              end

            receive do
              :stop_poll -> seen_any
            after
              0 -> poll_mode.(poll_mode, seen_any)
            end
          end

          poll_mode.(poll_mode, false)
        end)

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 link_fn: observe_dir_mode
               )

      send(watcher.pid, :stop_poll)
      _ = Task.await(watcher)

      assert_receive {:staged_dir_mode, 0o700}

      {:ok, final_dir_stat} = File.lstat(dst_secret_dir)
      {:ok, final_child_stat} = File.lstat(Path.join(dst_secret_dir, "token.txt"))
      {:ok, final_large_stat} = File.lstat(dst_secret_large)
      assert Bitwise.band(final_dir_stat.mode, 0o777) == 0o700
      assert Bitwise.band(final_child_stat.mode, 0o777) == 0o600
      assert Bitwise.band(final_large_stat.mode, 0o777) == 0o600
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
