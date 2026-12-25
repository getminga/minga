defmodule MingaEditor.Agent.ProjectMoveTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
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

  defmodule TransferFailHookProvider do
    @moduledoc false
    use GenServer

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts) do
      if hook = Keyword.get(opts, :on_start), do: hook.(opts)
      GenServer.start_link(__MODULE__, opts)
    end

    @spec working_folder(pid()) :: WorkingFolder.t() | nil
    def working_folder(pid), do: GenServer.call(pid, :working_folder)

    @impl GenServer
    def init(opts), do: {:ok, opts}

    @impl GenServer
    def handle_call(:working_folder, _from, opts),
      do: {:reply, Keyword.get(opts, :working_folder), opts}
  end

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
      {:ok, binding_a} = MoveBinding.pin(target_a)
      {:ok, binding_b} = MoveBinding.pin(target_b)

      state =
        make_state(dir)
        |> attach_session(id_a, session_a)
        |> attach_session(id_b, session_b)
        |> Conversations.update(id_a, &Conversation.set_status(&1, :thinking))
        |> Conversations.update(id_b, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(id_a, binding_a)
        |> ProjectMove.handle_tool_request(id_b, binding_b)

      assert ProjectMove.pending_tool_moves(state) == %{id_a => binding_a, id_b => binding_b}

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
      assert ProjectMove.pending_tool_moves(after_a) == %{id_b => binding_b}

      # Stale-busy race on a tool request re-queues for that exact session_id.
      requeued =
        ProjectMove.receive_event(
          after_a,
          {:prepared, id_b, session_b, binding_b, :tool, {:error, :session_busy}}
        )

      assert ProjectMove.pending_tool_moves(requeued) == %{id_b => binding_b}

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

    test "ToolApproval binds destination and creation status and offers only single-request decisions",
         %{tmp_dir: dir} do
      existing = Path.join(dir, "existing")
      missing = Path.join(dir, "missing")
      File.mkdir_p!(existing)

      {existing_preview, {:move, %MoveBinding{create?: false} = existing_binding}} =
        ToolApproval.prepare_approval("move_to_project", %{"path" => existing}, nil)

      assert "target: #{existing_binding.canonical_path}" in existing_preview.lines
      assert "status: existing directory" in existing_preview.lines

      {create_preview, {:move, %MoveBinding{create?: true} = create_binding}} =
        ToolApproval.prepare_approval("move_to_project", %{"path" => missing}, nil)

      assert "target: #{create_binding.canonical_path}" in create_preview.lines
      assert "status: will be created and initialized with git init" in create_preview.lines

      approval =
        ToolApproval.new(
          tool_call_id: "move-1",
          name: "move_to_project",
          args: %{"path" => missing}
        )

      assert approval.move_binding == create_binding
      assert approval.offer.actions == Offer.single_request().actions

      assert approval.offer.access_lines == [
               "Destination: #{create_binding.canonical_path}",
               "Will create and initialize with git init"
             ]

      assert Enum.map(approval.offer.actions, &{&1.key, &1.decision}) == [
               {"y", :approve},
               {"n", :reject}
             ]
    end
  end

  describe "stale move binding guards in ProjectMove and Session.change_working_folder" do
    test "rejects queued creation move without creating directory or reconfiguring session when target appears before execution",
         %{tmp_dir: dir} do
      session_id = "session-stale-create-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "notes.md"), "keep")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "created-after-approval")
      {:ok, binding} = MoveBinding.pin(target)

      state =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(session_id, binding)

      # Target directory comes into existence before the turn finishes and executes the move.
      File.mkdir_p!(target)

      after_idle =
        state
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)
        |> await_event()

      assert Session.working_folder(session) == scratch
      refute File.dir?(Path.join(target, ".git"))
      assert File.exists?(Path.join(scratch_dir, "notes.md"))
      assert after_idle.shell_runtime.state.notice.message =~ "changed after approval"
      assert ProjectMove.pending_tool_moves(after_idle) == %{}
    end

    test "rejects stale existing binding before git init, scratch file move, or provider reconfiguration",
         %{tmp_dir: dir} do
      session_id = "session-stale-exec-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      existing = Path.join(dir, "existing-before-exec")
      File.mkdir_p!(existing)
      {:ok, binding} = MoveBinding.pin(existing)

      # Delete existing target before execute_move_io runs.
      File.rm_rf!(existing)

      assert {:error, :move_target_changed} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      assert Session.working_folder(session) == scratch
      refute File.exists?(existing)
      assert File.exists?(Path.join(scratch_dir, "proto.ex"))
    end

    test "rejects stale binding while MoveToProjectConfirm y/n prompt waits", %{tmp_dir: dir} do
      session_id = "session-stale-confirm-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "confirm-target")
      {:ok, binding} = MoveBinding.pin(target)

      prompted =
        make_state(dir)
        |> attach_session(session_id, session)
        |> ProjectMove.handle_tool_request(session_id, binding)
        |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               prompted.shell_runtime.state.modal

      # Target changes while waiting on the scratch y/n confirmation prompt.
      File.mkdir_p!(target)

      after_confirm = MoveToProjectConfirm.on_submit("y", prompted, context) |> await_event()
      assert Session.working_folder(session) == scratch
      refute File.dir?(Path.join(target, ".git"))
      assert File.exists?(Path.join(scratch_dir, "proto.ex"))
      assert after_confirm.shell_runtime.state.notice.message =~ "changed after approval"
    end

    test "Session.change_working_folder rejects stale binding before reconfiguring provider", %{
      tmp_dir: dir
    } do
      session_id = "session-stale-folder-change-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      provider_before = Session.get_provider(session)
      proj_a = Path.join(dir, "proj-a")
      proj_b = Path.join(dir, "proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      link = Path.join(dir, "alias")
      File.ln_s!(proj_a, link)

      {:ok, binding} = MoveBinding.pin(link)

      # Retarget alias from proj_a to proj_b before Session.change_working_folder runs.
      File.rm!(link)
      File.ln_s!(proj_b, link)

      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)

      assert {:error, :move_target_changed} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_a),
                 move_binding: binding
               )

      assert Session.working_folder(session) == scratch
      assert Session.get_provider(session) == provider_before
    end

    test "multi-segment missing parent creates segments exclusively and rolls back created parents on leaf failure",
         %{tmp_dir: dir} do
      session_id = "session-multi-seg-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      # Leaf name exceeding NAME_MAX fails File.mkdir after seg1/seg2 are created exclusively.
      long_leaf = String.duplicate("a", 300)
      failing_target = Path.join([dir, "seg1", "seg2", long_leaf])
      {:ok, failing_binding} = MoveBinding.pin(failing_target)

      assert {:error, {:mkdir_failed, _, :enametoolong}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 failing_binding.target,
                 false,
                 move_binding: failing_binding,
                 session_id: session_id
               )

      refute File.exists?(Path.join(dir, "seg1"))
      assert Session.working_folder(session) == scratch

      # If an intermediate missing segment appears concurrently before execution, reject without descending.
      nested_target = Path.join([dir, "parent1", "parent2", "app"])
      {:ok, nested_binding} = MoveBinding.pin(nested_target)
      File.mkdir_p!(Path.join(dir, "parent1"))

      assert {:error, :move_target_changed} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 nested_binding.target,
                 false,
                 move_binding: nested_binding,
                 session_id: session_id
               )

      refute File.exists?(Path.join([dir, "parent1", "parent2"]))
      assert Session.working_folder(session) == scratch

      # Unmodified multi-segment creation succeeds end to end.
      clean_target = Path.join([dir, "clean1", "clean2", "app"])
      {:ok, clean_binding} = MoveBinding.pin(clean_target)
      canon_clean = clean_binding.canonical_path

      assert {:ok, ^canon_clean, true, false} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 clean_binding.target,
                 false,
                 move_binding: clean_binding,
                 session_id: session_id
               )

      assert File.dir?(Path.join(canon_clean, ".git"))
      assert Session.working_folder(session) == {:project, canon_clean}
    end

    test "Session.change_working_folder rejects swapped created directory before reconfiguring provider",
         %{tmp_dir: dir} do
      session_id = "session-swap-created-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      provider_before = Session.get_provider(session)
      target = Path.join(dir, "swapped-created")
      {:ok, binding} = MoveBinding.pin(target)

      File.mkdir_p!(Path.join(binding.canonical_path, ".git"))
      {:ok, orig_stat} = File.lstat(binding.canonical_path)
      orig_identity = Minga.Core.FileIdentity.from_stat(orig_stat)

      # Replace the created directory before Session.change_working_folder runs (keep old inode occupied).
      File.rename!(binding.canonical_path, Path.join(dir, "swapped-old"))
      File.mkdir_p!(Path.join(binding.canonical_path, ".git"))

      assert {:error, :move_target_changed} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(binding.canonical_path),
                 move_binding: binding,
                 created_identity: orig_identity
               )

      assert Session.working_folder(session) == scratch
      assert Session.get_provider(session) == provider_before
    end

    test "busy session does not leave an orphan repo and requeued creation move succeeds when idle",
         %{tmp_dir: dir} do
      session_id = "session-busy-requeue-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "busy-then-idle-app")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      state =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(session_id, binding)

      # Put the session's TurnExecution into an active turn while the move executes.
      :sys.replace_state(session, fn s ->
        {:ok, active} = MingaAgent.Session.TurnExecution.begin_turn(s.turn_execution)
        %{s | turn_execution: active}
      end)

      assert {:error, :session_busy} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 false,
                 move_binding: binding,
                 session_id: session_id
               )

      # No orphan directory or .git repo was left behind.
      refute File.exists?(canon_target)

      requeued =
        ProjectMove.receive_event(
          state,
          {:moved, session_id, binding, :tool, {:error, :session_busy}}
        )

      assert ProjectMove.pending_tool_moves(requeued) == %{session_id => binding}

      # Once the active turn finishes, the requeued creation binding succeeds cleanly.
      :sys.replace_state(session, fn s ->
        %{s | turn_execution: MingaAgent.Session.TurnExecution.reset(s.turn_execution)}
      end)

      moved =
        requeued
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)
        |> await_event()
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.dir?(Path.join(canon_target, ".git"))
      assert moved.shell_runtime.state.notice.message =~ "Created project"
      assert ProjectMove.pending_tool_moves(moved) == %{}
    end

    test "bound move binds provider ProjectView launch_folder to the moved directory identity", %{
      tmp_dir: dir
    } do
      session_id = "session-launch-pin-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "notes.txt"), "hello")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "pinned-dest")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      assert {:ok, ^canon_target, true, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      assert File.read!(Path.join(canon_target, "notes.txt")) == "hello"
      refute File.exists?(scratch_dir)

      # Verify the restarted provider carries a launch_folder pinned to the exact moved directory.
      session_state = :sys.get_state(session)
      launch = Keyword.get(session_state.provider.opts, :launch_folder)
      assert WorkingFolder.launch_directory?(launch, canon_target)

      assert %{project_root: ^canon_target, launch_folder: ^launch} =
               Keyword.get(session_state.provider.opts, :project_view)
    end

    test "stale :session_busy reply arriving after :idle transition still executes the pending move without spinning",
         %{tmp_dir: dir} do
      session_id = "session-idle-before-busy-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "idle-first-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      # Session finishes its turn and sends :idle to the editor BEFORE the Task's :session_busy reply arrives.
      idle_first =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)

      assert ProjectMove.pending_tool_moves(idle_first) == %{}

      # Now the delayed {:error, :session_busy} arrives while the session is already idle.
      retried =
        idle_first
        |> ProjectMove.receive_event(
          {:moved, session_id, binding, :tool, {:error, :session_busy}}
        )
        |> await_event()
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.dir?(Path.join(canon_target, ".git"))
      assert ProjectMove.pending_tool_moves(retried) == %{}

      # If the session is busy while editor status is :idle, retry once and park until :idle arrives.
      session_id_busy = "session-busy-mismatch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_busy} = WorkingFolder.scratch(session_id_busy)
      on_exit(fn -> File.rm_rf(scratch_busy) end)

      busy_session =
        start_session(
          session_id: session_id_busy,
          provider_opts: [working_folder: {:scratch, scratch_busy}, project_root: scratch_busy]
        )

      :sys.replace_state(busy_session, fn s ->
        {:ok, active} = MingaAgent.Session.TurnExecution.begin_turn(s.turn_execution)
        %{s | turn_execution: active}
      end)

      target_busy = Path.join(dir, "busy-mismatch-target")
      {:ok, binding_busy} = MoveBinding.pin(target_busy)

      parked =
        make_state(dir)
        |> attach_session(session_id_busy, busy_session)
        |> Conversations.update(session_id_busy, &Conversation.set_status(&1, :idle))
        |> ProjectMove.receive_event(
          {:moved, session_id_busy, binding_busy, :tool, {:error, :session_busy}}
        )
        |> await_event()
        |> await_event()

      assert ProjectMove.pending_tool_moves(parked) == %{session_id_busy => binding_busy}
      assert Session.working_folder(busy_session) == {:scratch, scratch_busy}

      # Clearing the turn and delivering :idle drains the parked move.
      :sys.replace_state(busy_session, fn s ->
        %{s | turn_execution: MingaAgent.Session.TurnExecution.reset(s.turn_execution)}
      end)

      drained =
        parked
        |> ProjectMove.run_pending_if_idle(busy_session, :idle)
        |> await_event()
        |> await_event()

      assert Session.working_folder(busy_session) == {:project, binding_busy.canonical_path}
      assert ProjectMove.pending_tool_moves(drained) == %{}
    end

    test "failed scratch transfer rolls back session folder, provider, and store without broadcasting folder change",
         %{tmp_dir: dir} do
      # Case 1: created target where scratch identity changes right before transfer (:move_target_changed).
      session_id = "session-transfer-stale-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      scratch_old = Path.join(dir, "scratch-old-#{System.unique_integer([:positive])}")
      store_dir = Path.join(dir, "store-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      on_exit(fn -> File.rm_rf(scratch_old) end)
      File.write!(Path.join(scratch_dir, "notes.txt"), "keep me")

      target = Path.join(dir, "transfer-stale-dest")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      on_start = fn opts ->
        if Keyword.get(opts, :project_root) == canon_target and not File.exists?(scratch_old) do
          File.rename!(scratch_dir, scratch_old)
          File.mkdir_p!(scratch_dir)
        end
      end

      session =
        start_session(
          session_id: session_id,
          provider: TransferFailHookProvider,
          provider_id: "test",
          persist?: true,
          session_store_dir: store_dir,
          artifact_runtime: MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime(),
          credentials_snapshot_fn: fn ->
            MingaAgent.Credentials.snapshot(fixture_credential_opts(dir))
          end,
          provider_opts: [working_folder: scratch, project_root: scratch_dir, on_start: on_start]
        )

      Session.subscribe(session)
      provider_before = Session.get_provider(session)
      assert is_pid(provider_before) and Process.alive?(provider_before)

      assert {:error, :move_target_changed} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      refute File.exists?(canon_target)
      assert Session.working_folder(session) == scratch
      provider_after = Session.get_provider(session)
      assert is_pid(provider_after) and Process.alive?(provider_after)
      assert :sys.get_state(provider_after)[:working_folder] == scratch
      assert :sys.get_state(provider_after)[:project_root] == scratch_dir
      assert :sys.get_state(session).provider.opts[:working_folder] == scratch
      assert :sys.get_state(session).provider.opts[:project_root] == scratch_dir
      assert {:error, :enoent} = SessionStore.load(session_id, store_dir)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}

      refute Enum.any?(Session.messages(session), fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)

      assert File.read!(Path.join(scratch_old, "notes.txt")) == "keep me"

      # Case 2: existing target where a colliding entry appears during rebind before transfer.
      session_id_col = "session-transfer-collision-#{System.unique_integer([:positive])}"
      {:scratch, scratch_col} = scratch_col_folder = WorkingFolder.scratch(session_id_col)
      on_exit(fn -> File.rm_rf(scratch_col) end)
      File.write!(Path.join(scratch_col, "README.md"), "scratch readme")

      existing_dest = Path.join(dir, "transfer-collision-dest")
      File.mkdir_p!(Path.join(existing_dest, ".git"))
      {:ok, existing_binding} = MoveBinding.pin(existing_dest)
      canon_existing = existing_binding.canonical_path
      colliding_file = Path.join(canon_existing, "README.md")

      on_start_col = fn opts ->
        if Keyword.get(opts, :project_root) == canon_existing do
          File.write!(colliding_file, "dest readme")
        end
      end

      session_col =
        start_session(
          session_id: session_id_col,
          provider: TransferFailHookProvider,
          provider_id: "test",
          persist?: true,
          session_store_dir: store_dir,
          artifact_runtime: MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime(),
          credentials_snapshot_fn: fn ->
            MingaAgent.Credentials.snapshot(fixture_credential_opts(dir))
          end,
          provider_opts: [
            working_folder: scratch_col_folder,
            project_root: scratch_col,
            on_start: on_start_col
          ]
        )

      Session.subscribe(session_col)

      assert {:error, {:collision, ^colliding_file}} =
               ProjectMove.execute_move_io(
                 session_col,
                 scratch_col_folder,
                 existing_binding.target,
                 true,
                 move_binding: existing_binding,
                 session_id: session_id_col
               )

      assert Session.working_folder(session_col) == scratch_col_folder
      col_provider_after = Session.get_provider(session_col)
      assert is_pid(col_provider_after) and Process.alive?(col_provider_after)
      assert :sys.get_state(col_provider_after)[:project_root] == scratch_col
      assert {:error, :enoent} = SessionStore.load(session_id_col, store_dir)
      refute_receive {:agent_event, ^session_col, {:working_folder_changed, _, _}}
      assert File.read!(Path.join(scratch_col, "README.md")) == "scratch readme"
      assert File.read!(colliding_file) == "dest readme"
    end

    test "raising or throwing before_commit callback rolls back session folder, provider, and store without crashing Session",
         %{tmp_dir: dir} do
      session_id = "session-before-commit-raise-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-raise-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      target = Path.join(dir, "raise-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)

      session =
        start_session(
          session_id: session_id,
          provider: TransferFailHookProvider,
          provider_id: "test",
          persist?: true,
          session_store_dir: store_dir,
          artifact_runtime: MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime(),
          credentials_snapshot_fn: fn ->
            MingaAgent.Credentials.snapshot(fixture_credential_opts(dir))
          end,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)

      assert {:error, {:before_commit_failed, %RuntimeError{message: "boom"}}} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_target),
                 before_commit: fn -> raise "boom" end
               )

      assert {:error, {:before_commit_failed, {:throw, :aborted}}} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_target),
                 before_commit: fn -> throw(:aborted) end
               )

      assert {:error, {:invalid_before_commit, :not_a_fun}} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_target),
                 before_commit: :not_a_fun
               )

      assert {:error, {:before_commit_failed, {:unexpected_result, :wat}}} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_target),
                 before_commit: fn -> :wat end
               )

      assert Process.alive?(session)
      assert Session.working_folder(session) == scratch
      provider_after = Session.get_provider(session)
      assert is_pid(provider_after) and Process.alive?(provider_after)
      assert :sys.get_state(provider_after)[:project_root] == scratch_dir
      assert {:error, :enoent} = SessionStore.load(session_id, store_dir)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}
    end

    test "partial scratch transfer failure rolls back already-moved entries, session folder, and provider",
         %{tmp_dir: dir} do
      session_id = "session-partial-transfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-partial-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "a-first.txt"), "first")
      File.write!(Path.join(scratch_dir, "z-second.txt"), "second")

      target = Path.join(dir, "partial-transfer-dest")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before partial failure")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      # First entry moves onto disk, second entry fails on a concurrent non-empty directory at dst.
      move_fn = fn src, dst ->
        if Path.basename(src) == "z-second.txt" do
          File.mkdir_p!(Path.join(dst, "occupied"))
        end

        File.rename(src, dst)
      end

      assert {:error, {:file_move_failed, _, :eisdir}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: move_fn
               )

      # First moved entry was rolled back to scratch_dir and second never left scratch_dir.
      assert File.read!(Path.join(scratch_dir, "a-first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "z-second.txt")) == "second"
      refute File.exists?(Path.join(canon_target, "a-first.txt"))
      assert File.dir?(Path.join(canon_target, "z-second.txt/occupied"))

      # Session, provider, and persisted store stayed in the original scratch folder.
      assert Session.working_folder(session) == scratch
      provider_after = Session.get_provider(session)
      assert is_pid(provider_after) and Process.alive?(provider_after)
      assert :sys.get_state(session).provider.opts[:project_root] == scratch_dir
      assert {:ok, stored} = SessionStore.load(session_id, store_dir)
      assert stored.stored_working_folder == WorkingFolder.stored(scratch)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}

      # Reopening from the persisted record recovers the original scratch folder cleanly.
      stop_and_wait(session)

      reopened =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, dir}, project_root: dir]
        )

      assert :ok = Session.load_session(reopened, session_id)
      assert Session.working_folder(reopened) == scratch
    end

    test "cross-volume (:exdev) 3-tuple cp_r and rm_rf errors normalize without crashing and keep all sources intact on failure",
         %{tmp_dir: dir} do
      session_id = "session-exdev-rollback-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-exdev-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "a-first.txt"), "first")
      File.write!(Path.join(scratch_dir, "z-second.txt"), "second")

      target = Path.join(dir, "exdev-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider: TransferFailHookProvider,
          provider_id: "test",
          persist?: true,
          session_store_dir: store_dir,
          artifact_runtime: MingaAgent.ArtifactRuntimeCase.start_temporary_artifact_runtime(),
          credentials_snapshot_fn: fn ->
            MingaAgent.Credentials.snapshot(fixture_credential_opts(dir))
          end,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)

      # Case 1: Entry 1 succeeds via :exdev staging (source preserved until all succeed),
      # entry 2 hits :exdev and File.cp_r returns a 3-tuple {:error, :eacces, path}.
      exdev_move_fn = fn _src, _dst -> {:error, :exdev} end

      failing_cp_r = fn src, stage ->
        if Path.basename(src) == "z-second.txt" do
          File.write!(stage, "partial")
          {:error, :eacces, src}
        else
          File.cp_r(src, stage)
        end
      end

      failing_second_path = Path.join(scratch_dir, "z-second.txt")

      assert {:error, {:file_move_failed, ^failing_second_path, {:eacces, ^failing_second_path}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: exdev_move_fn,
                 cp_r_fn: failing_cp_r
               )

      assert File.read!(Path.join(scratch_dir, "a-first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "z-second.txt")) == "second"
      refute File.exists?(canon_target)
      assert Session.working_folder(session) == scratch
      assert :sys.get_state(Session.get_provider(session))[:project_root] == scratch_dir
      assert {:error, :enoent} = SessionStore.load(session_id, store_dir)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}

      # Case 2: Both entries stage via :exdev into an existing target, then rm_rf fails with a 3-tuple on entry 1.
      existing = Path.join(dir, "exdev-existing")
      File.mkdir_p!(Path.join(existing, ".git"))
      {:ok, existing_binding} = MoveBinding.pin(existing)
      canon_existing = existing_binding.canonical_path
      first_src = Path.join(scratch_dir, "a-first.txt")

      failing_rm_rf = fn path ->
        if path == first_src do
          {:error, :eacces, first_src}
        else
          File.rm_rf(path)
        end
      end

      assert {:error, {:file_move_failed, ^first_src, {:eacces, ^first_src}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 existing_binding.target,
                 true,
                 move_binding: existing_binding,
                 session_id: session_id,
                 move_fn: exdev_move_fn,
                 rm_rf_fn: failing_rm_rf
               )

      assert File.read!(Path.join(scratch_dir, "a-first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "z-second.txt")) == "second"
      refute File.exists?(Path.join(canon_existing, "a-first.txt"))
      refute File.exists?(Path.join(canon_existing, "z-second.txt"))

      assert Enum.filter(File.ls!(canon_existing), &String.starts_with?(&1, ".minga-move-stage-")) ==
               []

      assert Session.working_folder(session) == scratch

      # Case 3: target_dir is swapped during :exdev staging; cleanup must NOT call rm_rf in the swapped directory.
      swapped_aside = Path.join(dir, "exdev-swapped-aside")
      on_exit(fn -> File.rm_rf(swapped_aside) end)
      test_pid = self()

      swap_cp_r = fn _src, stage ->
        File.rename!(canon_existing, swapped_aside)
        File.mkdir_p!(Path.join(canon_existing, ".git"))
        File.write!(stage, "in-replacement-dir")
        {:ok, [stage]}
      end

      tracking_rm_rf = fn path ->
        send(test_pid, {:rm_rf_called, path})
        File.rm_rf(path)
      end

      assert {:error,
              {:retain_target_failure, {:staged_cleanup_failed, _, :move_target_changed},
               ^canon_existing}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 existing_binding.target,
                 true,
                 move_binding: existing_binding,
                 session_id: session_id,
                 move_fn: exdev_move_fn,
                 cp_r_fn: swap_cp_r,
                 rm_rf_fn: tracking_rm_rf
               )

      refute_receive {:rm_rf_called, _}
      assert File.read!(Path.join(scratch_dir, "a-first.txt")) == "first"
      assert File.read!(Path.join(scratch_dir, "z-second.txt")) == "second"

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon_existing}}
    end

    test "partially deleted source directory on :exdev cleanup restores deleted children from staged copy",
         %{tmp_dir: dir} do
      session_id = "session-exdev-partial-dir-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      bundle_dir = Path.join(scratch_dir, "bundle")
      nested_dir = Path.join(bundle_dir, "nested")
      File.mkdir_p!(nested_dir)
      File.write!(Path.join(bundle_dir, "deleted-first.txt"), "restore-me")
      File.write!(Path.join(bundle_dir, "locked.txt"), "kept-in-src")
      File.write!(Path.join(nested_dir, "deleted-nested.txt"), "restore-nested")

      target = Path.join(dir, "partial-dir-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      exdev_move_fn = fn _src, _dst -> {:error, :exdev} end

      partial_rm_rf = fn path ->
        if path == bundle_dir do
          # Simulate File.rm_rf deleting some children before failing on a locked entry.
          File.rm!(Path.join(bundle_dir, "deleted-first.txt"))
          File.rm!(Path.join(nested_dir, "deleted-nested.txt"))
          {:error, :eacces, Path.join(bundle_dir, "locked.txt")}
        else
          File.rm_rf(path)
        end
      end

      assert {:error, {:file_move_failed, ^bundle_dir, {:eacces, _}}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: exdev_move_fn,
                 rm_rf_fn: partial_rm_rf
               )

      assert File.read!(Path.join(bundle_dir, "deleted-first.txt")) == "restore-me"
      assert File.read!(Path.join(bundle_dir, "locked.txt")) == "kept-in-src"
      assert File.read!(Path.join(nested_dir, "deleted-nested.txt")) == "restore-nested"
      refute File.exists?(canon_target)
      assert Session.working_folder(session) == scratch
    end

    test "slow scratch transfer outliving GenServer.call timeout awaits authoritative outcome without wiping created target",
         %{tmp_dir: dir} do
      session_id = "session-slow-timeout-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "payload.txt"), "important")

      target = Path.join(dir, "slow-transfer-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      slow_move_fn = fn src, dst ->
        Process.sleep(100)
        File.rename(src, dst)
      end

      assert {:ok, ^canon_target, true, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 call_timeout: 20,
                 move_fn: slow_move_fn
               )

      assert File.read!(Path.join(canon_target, "payload.txt")) == "important"
      assert File.dir?(Path.join(canon_target, ".git"))
      assert Session.working_folder(session) == {:project, canon_target}
    end

    test "late destination swap after scratch transfer rolls back moved files without persisting or broadcasting move",
         %{tmp_dir: dir} do
      session_id = "session-late-swap-after-transfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-late-swap-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "draft.txt"), "stay in scratch")

      proj_a = Path.join(dir, "late-proj-a")
      proj_b = Path.join(dir, "late-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      link = Path.join(dir, "late-alias")
      File.ln_s!(proj_a, link)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, binding} = MoveBinding.pin(link)

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before late swap")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      # File moves cleanly into canon_a, then the alias retargets to proj_b right before persist/commit.
      swap_after_transfer = fn src, dst ->
        result = File.rename(src, dst)
        File.rm!(link)
        File.ln_s!(proj_b, link)
        result
      end

      assert {:error, :move_target_changed} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: swap_after_transfer
               )

      assert File.read!(Path.join(scratch_dir, "draft.txt")) == "stay in scratch"
      refute File.exists?(Path.join(canon_a, "draft.txt"))
      assert Session.working_folder(session) == scratch
      assert :sys.get_state(session).provider.opts[:project_root] == scratch_dir
      assert {:ok, stored} = SessionStore.load(session_id, store_dir)
      assert stored.stored_working_folder == WorkingFolder.stored(scratch)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}
    end

    test "failed transfer and post-transfer persist failure keep original durable SessionStore record authoritative",
         %{tmp_dir: dir} do
      # Case 1: store_dir is unwritable before move begins; pre-transfer rollback checkpoint fails
      # before any scratch file is moved and original scratch record on disk is never overwritten.
      session_id = "session-durable-transfer-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-blocked-#{System.unique_integer([:positive])}")
      store_aside = Path.join(dir, "store-aside-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      on_exit(fn -> File.rm_rf(store_aside) end)
      File.write!(Path.join(scratch_dir, "notes.txt"), "keep durable")

      arm_save_fault? = :atomics.new(1, [])

      injector = fn
        :before_session_snapshot_rename ->
          if :atomics.get(arm_save_fault?, 1) == 1 do
            {:error, :eacces}
          else
            :ok
          end

        _other ->
          :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before blocked store")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert {:ok, initial_stored} = SessionStore.load(session_id, store_dir)
      assert initial_stored.stored_working_folder == WorkingFolder.stored(scratch)

      target = Path.join(dir, "durable-fail-target")
      {:ok, binding} = MoveBinding.pin(target)

      File.rename!(store_dir, store_aside)
      File.write!(store_dir, "not a directory")

      assert {:error, _reason} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      File.rm_rf!(store_dir)
      File.rename!(store_aside, store_dir)

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "notes.txt")) == "keep durable"
      refute File.exists?(binding.canonical_path)
      assert {:ok, reloaded_stored} = SessionStore.load(session_id, store_dir)
      assert reloaded_stored.stored_working_folder == WorkingFolder.stored(scratch)

      # Case 2: transfer succeeds, then primary SessionStore write fails; transferred file rolls
      # back to scratch_dir, checkpoint cleans up, and original durable record remains intact.
      canon_target = binding.canonical_path

      move_then_arm_save_fault = fn src, dst ->
        res = File.rename(src, dst)
        :atomics.put(arm_save_fault?, 1, 1)
        res
      end

      assert {:error, :eacces} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: move_then_arm_save_fault
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "notes.txt")) == "keep durable"
      refute File.exists?(canon_target)
      assert {:ok, final_stored} = SessionStore.load(session_id, store_dir)
      assert final_stored.stored_working_folder == WorkingFolder.stored(scratch)
    end

    test "reconciles :snapshot_commit_uncertain (:after_rename) failure and surfaces rollback persistence errors",
         %{tmp_dir: dir} do
      # Case 1: :after_rename sync fails after replacing record with destination; Session reconciles and restores scratch.
      session_id = "session-uncertain-reconcile-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-uncertain-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "notes.txt"), "uncertain keep")

      arm_uncertain? = :atomics.new(1, [])

      injector = fn
        :after_session_snapshot_rename ->
          if :atomics.compare_exchange(arm_uncertain?, 1, 1, 2) == :ok do
            {:error, :post_rename_sync_failed}
          else
            :ok
          end

        _other ->
          :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before uncertain commit")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      :atomics.put(arm_uncertain?, 1, 1)
      target = Path.join(dir, "uncertain-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      assert {:error, {:snapshot_commit_uncertain, :post_rename_sync_failed}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "notes.txt")) == "uncertain keep"
      refute File.exists?(canon_target)
      assert {:ok, reconciled} = SessionStore.load_recoverable(session_id, store_dir)
      assert reconciled.stored_working_folder == WorkingFolder.stored(scratch)

      # Case 2: :after_rename replaces record AND rollback save also fails; explicit {:rollback_persist_failed, ...} surfaces.
      session_id_fail = "session-uncertain-rollback-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_fail} = scratch_fail_folder = WorkingFolder.scratch(session_id_fail)
      on_exit(fn -> File.rm_rf(scratch_fail) end)
      File.write!(Path.join(scratch_fail, "notes.txt"), "fail rollback save")

      arm_fail_uncertain? = :atomics.new(1, [])
      fail_rollback? = :atomics.new(1, [])

      fail_injector = fn
        :after_session_snapshot_rename ->
          if :atomics.compare_exchange(arm_fail_uncertain?, 1, 1, 2) == :ok do
            :atomics.put(fail_rollback?, 1, 1)
            {:error, :post_rename_sync_failed}
          else
            :ok
          end

        :before_session_snapshot_rename ->
          if :atomics.get(fail_rollback?, 1) == 1 do
            {:error, :rollback_save_failed}
          else
            :ok
          end

        _other ->
          :ok
      end

      session_fail =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_fail,
          session_store_fault_injector: fail_injector,
          provider_opts: [working_folder: scratch_fail_folder, project_root: scratch_fail]
        )

      Session.subscribe(session_fail)

      assert :ok =
               Session.send_prompt(session_fail, "Initial turn before uncertain rollback failure")

      assert_receive {:agent_event, ^session_fail, {:status_changed, :idle}}

      :atomics.put(arm_fail_uncertain?, 1, 1)
      target_fail = Path.join(dir, "uncertain-rollback-fail-target")
      {:ok, binding_fail} = MoveBinding.pin(target_fail)

      assert {:error,
              {:rollback_persist_failed, {:snapshot_commit_uncertain, :post_rename_sync_failed},
               :rollback_save_failed}} =
               ProjectMove.execute_move_io(
                 session_fail,
                 scratch_fail_folder,
                 binding_fail.target,
                 true,
                 move_binding: binding_fail,
                 session_id: session_id_fail
               )

      assert Session.working_folder(session_fail) == scratch_fail_folder
      assert File.read!(Path.join(scratch_fail, "notes.txt")) == "fail rollback save"

      assert {:ok, reopened_fail_record} =
               SessionStore.load_recoverable(session_id_fail, store_dir)

      canon_fail_target = binding_fail.canonical_path

      assert reopened_fail_record.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_fail,
               "target" => canon_fail_target
             }

      refute Enum.any?(reopened_fail_record.messages, fn
               {:system, content, _} when is_binary(content) ->
                 content =~ "Working folder changed to"

               _ ->
                 false
             end)

      reopened_fail =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: scratch_fail_folder, project_root: scratch_fail]
        )

      assert :ok = Session.load_session(reopened_fail, session_id_fail)

      assert Session.working_folder(reopened_fail) ==
               {:unavailable, {:interrupted_move, scratch_fail, canon_fail_target}}
    end

    test "reopening stays on last accepted folder and omits success notice when late verification rejects move and compensating save fails",
         %{tmp_dir: dir} do
      session_id = "session-late-reject-rollback-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-late-rollback-fail-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "draft.txt"), "keep durable")

      proj_a = Path.join(dir, "late-rb-proj-a")
      proj_b = Path.join(dir, "late-rb-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      link = Path.join(dir, "late-rb-alias")
      File.ln_s!(proj_a, link)
      {:ok, binding} = MoveBinding.pin(link)

      swap_on_candidate_persist? = :atomics.new(1, [])
      fail_compensating_save? = :atomics.new(1, [])

      injector = fn
        :after_session_snapshot_rename ->
          if :atomics.compare_exchange(swap_on_candidate_persist?, 1, 1, 2) == :ok do
            File.rm!(link)
            File.ln_s!(proj_b, link)
            :atomics.put(fail_compensating_save?, 1, 1)
          end

          :ok

        :before_session_snapshot_rename ->
          if :atomics.get(fail_compensating_save?, 1) == 1 do
            {:error, :compensating_save_failed}
          else
            :ok
          end

        _other ->
          :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial saved turn")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      # Arm the injector inside move_fn so the candidate snapshot commits proj_a to
      # primary storage, :after_session_snapshot_rename swaps the destination symlink,
      # verify_persisted_folder_commit rejects the move, and the compensating save fails.
      arm_late_swap_after_transfer = fn src, dst ->
        result = File.rename(src, dst)
        :atomics.put(swap_on_candidate_persist?, 1, 1)
        result
      end

      assert {:error, {:rollback_persist_failed, :move_target_changed, :compensating_save_failed}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: arm_late_swap_after_transfer
               )

      assert {:ok, primary_rejected} =
               SessionStore.load_recoverable(session_id, store_dir, ignore_folder_rollback: true)

      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      assert primary_rejected.stored_working_folder == WorkingFolder.stored({:project, canon_a})

      refute Enum.any?(primary_rejected.messages, fn
               {:system, content, _} when is_binary(content) ->
                 content =~ "Working folder changed to"

               _ ->
                 false
             end)

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "draft.txt")) == "keep durable"

      refute Enum.any?(Session.messages(session), fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)

      assert {:ok, stored} = SessionStore.load_recoverable(session_id, store_dir)

      assert stored.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_dir,
               "target" => canon_a
             }

      refute Enum.any?(stored.messages, fn
               {:system, content, _} when is_binary(content) ->
                 content =~ "Working folder changed to"

               _ ->
                 false
             end)

      assert {:ok, :resumable} = SessionStore.scratch_cleanup_status(scratch_dir, store_dir)

      stop_and_wait(session)

      reopened =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, dir}, project_root: dir]
        )

      assert :ok = Session.load_session(reopened, session_id)

      assert Session.working_folder(reopened) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon_a}}

      refute Enum.any?(Session.messages(reopened), fn
               {:system, text, _} -> text =~ "Working folder changed to"
               _ -> false
             end)
    end

    test "destination swap after transfer preserves {:retain_target_failure, ...} and surfaces retained path",
         %{tmp_dir: dir} do
      session_id = "session-retain-target-notice-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      aside = Path.join(dir, "dest-swapped-aside")
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      on_exit(fn -> File.rm_rf(aside) end)
      File.write!(Path.join(scratch_dir, "keep-me.txt"), "transferred payload")

      dest = Path.join(dir, "retain-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon_dest = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      replace_dest_after_move = fn src, dst ->
        res = File.rename(src, dst)
        File.rename!(canon_dest, aside)
        File.mkdir_p!(Path.join(canon_dest, ".git"))
        res
      end

      result =
        ProjectMove.execute_move_io(
          session,
          scratch,
          binding.target,
          true,
          move_binding: binding,
          session_id: session_id,
          move_fn: replace_dest_after_move
        )

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_dest}} = result

      collapsed = Minga.Project.collapse_home(canon_dest)
      formatted = ProjectMove.format_error(elem(result, 1))
      assert formatted =~ collapsed
      assert formatted =~ "last known destination path is #{collapsed}"

      notified =
        make_state(dir)
        |> ProjectMove.receive_event({:moved, session_id, binding, :tool, result})

      assert notified.shell_runtime.state.notice.message =~ collapsed

      assert notified.shell_runtime.state.notice.message =~
               "last known destination path is #{collapsed}"

      assert File.read!(Path.join(aside, "keep-me.txt")) == "transferred payload"
      assert File.ls!(canon_dest) == [".git"]

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon_dest}}

      assert WorkingFolder.read_only?(Session.working_folder(session))
      refusal = WorkingFolder.refusal(Session.working_folder(session))
      assert refusal =~ Minga.Project.collapse_home(scratch_dir)
      assert refusal =~ collapsed
      assert {:error, :read_only} = Session.change_working_folder(session, {:project, canon_dest})
    end

    test "propagates :retain_target from early transfer error and cross-volume cleanup swap", %{
      tmp_dir: dir
    } do
      # Case A: early transfer error in transfer_single_entry after dest was swapped away.
      session_id_a = "session-early-retain-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      aside_a = Path.join(dir, "early-aside")
      on_exit(fn -> File.rm_rf(scratch_a) end)
      on_exit(fn -> File.rm_rf(aside_a) end)
      File.write!(Path.join(scratch_a, "a.txt"), "first payload")
      File.write!(Path.join(scratch_a, "b.txt"), "second payload")

      dest_a = Path.join(dir, "early-retain-dest")
      File.mkdir_p!(Path.join(dest_a, ".git"))
      {:ok, binding_a} = MoveBinding.pin(dest_a)
      canon_a = binding_a.canonical_path

      session_a =
        start_session(
          session_id: session_id_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      swap_after_first_entry = fn src, dst ->
        res = File.rename(src, dst)
        File.rename!(canon_a, aside_a)
        File.mkdir_p!(Path.join(canon_a, ".git"))
        res
      end

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_a}} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a,
                 move_fn: swap_after_first_entry
               )

      assert File.read!(Path.join(aside_a, "a.txt")) == "first payload"
      assert File.read!(Path.join(scratch_a, "b.txt")) == "second payload"

      assert Session.working_folder(session_a) ==
               {:unavailable, {:interrupted_move, scratch_a, canon_a}}

      # Case B: cross-volume (:exdev) cleanup swap in do_delete_exdev_sources after a renamed entry.
      session_id_b = "session-exdev-cleanup-retain-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      aside_b = Path.join(dir, "exdev-cleanup-aside")
      on_exit(fn -> File.rm_rf(scratch_b) end)
      on_exit(fn -> File.rm_rf(aside_b) end)
      File.write!(Path.join(scratch_b, "a.txt"), "renamed payload")
      File.write!(Path.join(scratch_b, "b.txt"), "exdev payload")

      dest_b = Path.join(dir, "exdev-cleanup-dest")
      File.mkdir_p!(Path.join(dest_b, ".git"))
      {:ok, binding_b} = MoveBinding.pin(dest_b)
      canon_b = binding_b.canonical_path

      session_b =
        start_session(
          session_id: session_id_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      move_mixed = fn src, dst ->
        case Path.basename(src) do
          "a.txt" -> File.rename(src, dst)
          _other -> {:error, :exdev}
        end
      end

      File.write!(Path.join(scratch_b, "c.txt"), "second exdev payload")

      rm_after_first_exdev = fn path ->
        res = File.rm_rf(path)

        if Path.basename(path) == "b.txt" and String.starts_with?(path, scratch_b) do
          File.rename!(canon_b, aside_b)
          File.mkdir_p!(Path.join(canon_b, ".git"))
        end

        res
      end

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_b}} =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b,
                 move_fn: move_mixed,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_after_first_exdev
               )

      assert File.read!(Path.join(aside_b, "a.txt")) == "renamed payload"
      assert File.read!(Path.join(scratch_b, "c.txt")) == "second exdev payload"

      assert Session.working_folder(session_b) ==
               {:unavailable, {:interrupted_move, scratch_b, canon_b}}
    end

    test "committed folder move durably supersedes surviving rollback checkpoint when checkpoint removal fails",
         %{tmp_dir: dir} do
      session_id = "session-cleanup-fail-supersede-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-cleanup-fail-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "moved.txt"), "moved payload")

      target = Path.join(dir, "committed-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      injector = fn
        :before_folder_rollback_remove -> {:error, :eacces}
        _other -> :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before move")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.read!(Path.join(canon_target, "moved.txt")) == "moved payload"

      rollback_checkpoint =
        Path.join([
          SessionStore.sessions_dir(store_dir),
          ".folder_rollback",
          "#{session_id}.json"
        ])

      assert File.exists?(rollback_checkpoint)

      # Even with the stale checkpoint file still on disk, reopening reads the committed
      # destination folder rather than reverting to scratch.
      assert {:ok, reopened_record} = SessionStore.load_recoverable(session_id, store_dir)

      assert reopened_record.stored_working_folder ==
               WorkingFolder.stored({:project, canon_target})

      assert Enum.any?(reopened_record.messages, fn
               {:system, content, _} when is_binary(content) ->
                 content =~ "Working folder changed to"

               _ ->
                 false
             end)

      # A subsequent ordinary save whose checkpoint removal still fails with :eacces must
      # preserve settled_move_token so the committed project never reverts to an interrupted
      # move on reopen.
      assert :ok =
               SessionStore.save(
                 %{reopened_record | title: "Ordinary save after cleanup failure"},
                 store_dir,
                 fault_injector: injector
               )

      assert File.exists?(rollback_checkpoint)

      assert {:ok, post_save_record} = SessionStore.load_recoverable(session_id, store_dir)

      assert post_save_record.title == "Ordinary save after cleanup failure"

      assert post_save_record.stored_working_folder ==
               WorkingFolder.stored({:project, canon_target})

      # Same preservation holds for rolled_back_move_token across ordinary saves when checkpoint
      # removal keeps failing after a clean rollback.
      rb_id = "session-rb-cleanup-fail-#{System.unique_integer([:positive])}"
      {:scratch, rb_scratch_dir} = rb_scratch = WorkingFolder.scratch(rb_id)
      on_exit(fn -> File.rm_rf(rb_scratch_dir) end)

      rb_record =
        reopened_record
        |> Map.put(:id, rb_id)
        |> Map.put(:working_folder, rb_scratch)
        |> Map.delete(:stored_working_folder)

      assert :ok = SessionStore.save(rb_record, store_dir)

      assert {:ok, {:staged, rb_token}} = SessionStore.stage_folder_rollback(rb_id, store_dir)
      assert :ok = SessionStore.mark_folder_rollback_in_progress(rb_id, store_dir)

      assert :ok =
               SessionStore.save(
                 rb_record,
                 store_dir,
                 rolled_back_move_token: rb_token,
                 fault_injector: injector
               )

      assert :ok =
               SessionStore.save(
                 %{rb_record | title: "Ordinary save after rollback"},
                 store_dir,
                 fault_injector: injector
               )

      assert {:ok, post_rb_save} = SessionStore.load_recoverable(rb_id, store_dir)
      assert post_rb_save.title == "Ordinary save after rollback"
      assert post_rb_save.stored_working_folder == WorkingFolder.stored(rb_scratch)

      :ok = GenServer.stop(session)

      reopened =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, canon_target}, project_root: canon_target]
        )

      assert :ok = Session.load_session(reopened, session_id)
      assert Session.working_folder(reopened) == {:project, canon_target}
    end

    test "propagates :retain_target from :delete_failed identity mismatch and missing-source restore failure",
         %{tmp_dir: dir} do
      # Case 1: :delete_failed entry cannot verify directory identity during rollback.
      session_id_id = "session-delete-failed-id-#{System.unique_integer([:positive])}"
      {:scratch, scratch_id} = scratch_id_folder = WorkingFolder.scratch(session_id_id)
      aside_id = Path.join(dir, "delete-failed-aside")
      on_exit(fn -> File.rm_rf(scratch_id) end)
      on_exit(fn -> File.rm_rf(aside_id) end)
      File.write!(Path.join(scratch_id, "a.txt"), "copy payload")

      dest_id = Path.join(dir, "delete-failed-id-dest")
      File.mkdir_p!(Path.join(dest_id, ".git"))
      {:ok, binding_id} = MoveBinding.pin(dest_id)
      canon_id = binding_id.canonical_path

      session_id_proc =
        start_session(
          session_id: session_id_id,
          provider_opts: [working_folder: scratch_id_folder, project_root: scratch_id]
        )

      rm_swap_and_fail = fn path ->
        if Path.basename(path) == "a.txt" and String.starts_with?(path, scratch_id) do
          File.rename!(canon_id, aside_id)
          File.mkdir_p!(Path.join(canon_id, ".git"))
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, {:eacces, _}}, ^canon_id}} =
               ProjectMove.execute_move_io(
                 session_id_proc,
                 scratch_id_folder,
                 binding_id.target,
                 true,
                 move_binding: binding_id,
                 session_id: session_id_id,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_swap_and_fail
               )

      assert File.read!(Path.join(aside_id, "a.txt")) == "copy payload"

      assert Session.working_folder(session_id_proc) ==
               {:unavailable, {:interrupted_move, scratch_id, canon_id}}

      # Case 2: :delete_failed entry has src already deleted (:enoent) and restoring dst -> src fails.
      session_id_enoent = "session-delete-failed-enoent-#{System.unique_integer([:positive])}"

      {:scratch, scratch_enoent} =
        scratch_enoent_folder = WorkingFolder.scratch(session_id_enoent)

      on_exit(fn -> File.rm_rf(scratch_enoent) end)
      File.write!(Path.join(scratch_enoent, "only-copy.txt"), "precious payload")

      dest_enoent = Path.join(dir, "delete-failed-enoent-dest")
      File.mkdir_p!(Path.join(dest_enoent, ".git"))
      {:ok, binding_enoent} = MoveBinding.pin(dest_enoent)
      canon_enoent = binding_enoent.canonical_path

      session_enoent =
        start_session(
          session_id: session_id_enoent,
          provider_opts: [working_folder: scratch_enoent_folder, project_root: scratch_enoent]
        )

      rm_after_deleting_src = fn path ->
        if Path.basename(path) == "only-copy.txt" and String.starts_with?(path, scratch_enoent) do
          File.rm!(path)
          {:error, :eio, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, {:eio, _}}, ^canon_enoent}} =
               ProjectMove.execute_move_io(
                 session_enoent,
                 scratch_enoent_folder,
                 binding_enoent.target,
                 true,
                 move_binding: binding_enoent,
                 session_id: session_id_enoent,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 restore_fn: fn _dst, _src -> {:error, :eacces} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_after_deleting_src
               )

      assert File.read!(Path.join(canon_enoent, "only-copy.txt")) == "precious payload"
      refute File.exists?(Path.join(scratch_enoent, "only-copy.txt"))

      assert Session.working_folder(session_enoent) ==
               {:unavailable, {:interrupted_move, scratch_enoent, canon_enoent}}
    end

    test "surviving stale rollback checkpoint never masks corrupted primary record on reopen, save, or staging",
         %{tmp_dir: dir} do
      session_id = "session-stale-corrupt-primary-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-stale-corrupt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "moved.txt"), "payload")

      target = Path.join(dir, "corrupt-after-move-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      injector = fn
        :before_folder_rollback_remove -> {:error, :eacces}
        _other -> :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before move")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      stop_and_wait(session)

      rollback_checkpoint =
        Path.join([
          SessionStore.sessions_dir(store_dir),
          ".folder_rollback",
          "#{session_id}.json"
        ])

      primary_path = Path.join(SessionStore.sessions_dir(store_dir), "#{session_id}.json")
      assert File.exists?(rollback_checkpoint)

      # Corrupt the committed primary record; reopening, saving, and staging must surface the
      # primary read/decode failure instead of reverting to Move 1's stale checkpoint.
      File.write!(primary_path, "not json{")

      assert {:error, %JSON.DecodeError{}} = SessionStore.load_recoverable(session_id, store_dir)

      assert {:error, %JSON.DecodeError{}} =
               SessionStore.save(
                 %{
                   id: session_id,
                   model_name: "openai:gpt-6.1-sol",
                   provider_name: "native",
                   working_folder: scratch,
                   messages: [],
                   usage: %MingaAgent.TurnUsage{},
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 store_dir
               )

      assert {:error, %JSON.DecodeError{}} =
               SessionStore.stage_folder_rollback(session_id, store_dir)

      assert File.read!(primary_path) == "not json{"
    end

    test "resolves uncertain final noticed commit before reversing transfer and keeps files consistent on unreadable recovery + compensating failure",
         %{tmp_dir: dir} do
      # Subcase A: final noticed commit hits :after_rename uncertainty, disk already holds noticed
      # without folder_commit_pending; Session resolves the commit instead of reversing files.
      session_id_a = "session-uncertain-final-resolve-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      store_dir = Path.join(dir, "store-uncertain-final-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_a) end)
      File.write!(Path.join(scratch_a, "keep.txt"), "final commit payload")

      target_a = Path.join(dir, "uncertain-final-target-a")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, binding_a} = MoveBinding.pin(target_a)
      canon_a = binding_a.canonical_path

      arm_final_uncertain? = :atomics.new(1, [])
      arm_compensating_fail? = :atomics.new(1, [])
      rename_count_a = :atomics.new(1, [])

      injector_a = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_uncertain?, 1) == 1 do
            n = :atomics.add_get(rename_count_a, 1, 1)

            # 1st rename is candidate (with folder_commit_pending); 2nd rename is final noticed.
            if n == 2 do
              :atomics.put(arm_compensating_fail?, 1, 1)
              {:error, :final_post_rename_fault}
            else
              :ok
            end
          else
            :ok
          end

        :before_session_snapshot_rename ->
          if :atomics.get(arm_compensating_fail?, 1) == 1 do
            {:error, :compensating_save_failed}
          else
            :ok
          end

        _other ->
          :ok
      end

      session_a =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_a,
          session_store_fault_injector: injector_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      Session.subscribe(session_a)
      assert :ok = Session.send_prompt(session_a, "Initial turn before final uncertain")
      assert_receive {:agent_event, ^session_a, {:status_changed, :idle}}

      :atomics.put(arm_final_uncertain?, 1, 1)

      assert {:ok, ^canon_a, false, true} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a
               )

      assert Session.working_folder(session_a) == {:project, canon_a}
      assert File.read!(Path.join(canon_a, "keep.txt")) == "final commit payload"
      refute File.exists?(scratch_a)
      assert_receive {:agent_event, ^session_a, {:working_folder_changed, ^session_id_a, _}}

      stop_and_wait(session_a)

      assert {:ok, record_a} = SessionStore.load_recoverable(session_id_a, store_dir)
      assert record_a.stored_working_folder == WorkingFolder.stored({:project, canon_a})

      reopened_a =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      assert :ok = Session.load_session(reopened_a, session_id_a)
      assert Session.working_folder(reopened_a) == {:project, canon_a}
      stop_and_wait(reopened_a)

      # Subcase B: final noticed rename hits :after_rename uncertainty, recovery sync also fails so
      # primary is unreadable, AND compensating save fails; files remain at canon_b matching disk
      # instead of splitting files back to scratch while primary on disk holds canon_b.
      session_id_b = "session-uncertain-final-unreadable-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      on_exit(fn -> File.rm_rf(scratch_b) end)
      File.write!(Path.join(scratch_b, "keep-b.txt"), "subcase b payload")

      target_b = Path.join(dir, "uncertain-final-target-b")
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, binding_b} = MoveBinding.pin(target_b)
      canon_b = binding_b.canonical_path

      arm_final_b? = :atomics.new(1, [])
      block_recovery_sync_b? = :atomics.new(1, [])
      fail_compensating_b? = :atomics.new(1, [])
      rename_count_b = :atomics.new(1, [])

      injector_b = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_b?, 1) == 1 do
            n = :atomics.add_get(rename_count_b, 1, 1)

            if n == 2 do
              :atomics.put(block_recovery_sync_b?, 1, 1)
              :atomics.put(fail_compensating_b?, 1, 1)
              {:error, :final_post_rename_fault}
            else
              :ok
            end
          else
            :ok
          end

        :before_session_snapshot_recovery_sync ->
          if :atomics.compare_exchange(block_recovery_sync_b?, 1, 1, 2) == :ok do
            {:error, :recovery_sync_unavailable}
          else
            :ok
          end

        :before_session_snapshot_rename ->
          if :atomics.get(fail_compensating_b?, 1) == 1 do
            {:error, :compensating_save_failed}
          else
            :ok
          end

        _other ->
          :ok
      end

      session_b =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_b,
          session_store_fault_injector: injector_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      Session.subscribe(session_b)
      assert :ok = Session.send_prompt(session_b, "Initial turn before unreadable final")
      assert_receive {:agent_event, ^session_b, {:status_changed, :idle}}

      :atomics.put(arm_final_b?, 1, 1)

      assert {:error,
              {:folder_commit_uncertain, ^canon_b,
               {:snapshot_commit_uncertain, :final_post_rename_fault}, :compensating_save_failed}} =
               result_b =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b
               )

      assert ProjectMove.format_error(elem(result_b, 1)) =~ Minga.Project.collapse_home(canon_b)
      assert Session.working_folder(session_b) == {:unavailable, {:uncertain_move, canon_b}}
      assert WorkingFolder.read_only?(Session.working_folder(session_b))
      assert {:error, :read_only} = Session.change_working_folder(session_b, {:project, canon_b})
      assert {:error, {:conversation_read_only, _}} = Session.send_prompt(session_b, "Blocked")
      assert File.read!(Path.join(canon_b, "keep-b.txt")) == "subcase b payload"
      refute File.exists?(Path.join(scratch_b, "keep-b.txt"))
      stop_and_wait(session_b)

      :atomics.put(block_recovery_sync_b?, 1, 0)
      assert {:ok, record_b} = SessionStore.load_recoverable(session_id_b, store_dir)
      assert record_b.stored_working_folder == WorkingFolder.stored({:project, canon_b})
    end

    test "propagates :retain_target from {:copied, ...} rollback failures and restore_existing_dst :enoent",
         %{tmp_dir: dir} do
      # Case 1: {:copied, ...} entry copied cleanly, later entry fails, and rm_rf_fn fails cleaning up dst.
      session_id_rm = "session-copied-rm-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_rm} = scratch_rm_folder = WorkingFolder.scratch(session_id_rm)
      on_exit(fn -> File.rm_rf(scratch_rm) end)
      File.write!(Path.join(scratch_rm, "a.txt"), "copied payload")
      File.write!(Path.join(scratch_rm, "b.txt"), "second payload")

      dest_rm = Path.join(dir, "copied-rm-fail-dest")
      File.mkdir_p!(Path.join(dest_rm, ".git"))
      {:ok, binding_rm} = MoveBinding.pin(dest_rm)
      canon_rm = binding_rm.canonical_path

      session_rm =
        start_session(
          session_id: session_id_rm,
          provider_opts: [working_folder: scratch_rm_folder, project_root: scratch_rm]
        )

      move_exdev_then_fail_b = fn src, _dst ->
        case Path.basename(src) do
          "a.txt" -> {:error, :exdev}
          "b.txt" -> {:error, :eacces}
        end
      end

      rm_fail_copied_dst = fn path ->
        if Path.basename(path) == "a.txt" and String.starts_with?(path, canon_rm) do
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, :eacces}, ^canon_rm}} =
               ProjectMove.execute_move_io(
                 session_rm,
                 scratch_rm_folder,
                 binding_rm.target,
                 true,
                 move_binding: binding_rm,
                 session_id: session_id_rm,
                 move_fn: move_exdev_then_fail_b,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_fail_copied_dst
               )

      assert File.read!(Path.join(canon_rm, "a.txt")) == "copied payload"
      assert File.read!(Path.join(scratch_rm, "a.txt")) == "copied payload"

      assert Session.working_folder(session_rm) ==
               {:unavailable, {:interrupted_move, scratch_rm, canon_rm}}

      # Case 2: {:copied, ...} entry cannot verify source (src vanished) during rollback.
      session_id_missing = "session-copied-missing-src-#{System.unique_integer([:positive])}"

      {:scratch, scratch_missing} =
        scratch_missing_folder = WorkingFolder.scratch(session_id_missing)

      on_exit(fn -> File.rm_rf(scratch_missing) end)
      File.write!(Path.join(scratch_missing, "a.txt"), "copied payload")
      File.write!(Path.join(scratch_missing, "b.txt"), "trigger failure")

      dest_missing = Path.join(dir, "copied-missing-src-dest")
      File.mkdir_p!(Path.join(dest_missing, ".git"))
      {:ok, binding_missing} = MoveBinding.pin(dest_missing)
      canon_missing = binding_missing.canonical_path

      session_missing =
        start_session(
          session_id: session_id_missing,
          provider_opts: [working_folder: scratch_missing_folder, project_root: scratch_missing]
        )

      move_delete_a_on_b = fn src, _dst ->
        case Path.basename(src) do
          "a.txt" ->
            {:error, :exdev}

          "b.txt" ->
            File.rm!(Path.join(scratch_missing, "a.txt"))
            {:error, :eio}
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, :eio}, ^canon_missing}} =
               ProjectMove.execute_move_io(
                 session_missing,
                 scratch_missing_folder,
                 binding_missing.target,
                 true,
                 move_binding: binding_missing,
                 session_id: session_id_missing,
                 move_fn: move_delete_a_on_b,
                 cp_r_fn: &File.cp_r/2
               )

      assert File.read!(Path.join(canon_missing, "a.txt")) == "copied payload"

      assert Session.working_folder(session_missing) ==
               {:unavailable, {:interrupted_move, scratch_missing, canon_missing}}

      # Case 3: restore_existing_dst gets {:error, :enoent} from restore_renamed_entry and must
      # return :retain_target rather than collapsing :enoent to :ok.
      session_id_enoent = "session-restore-enoent-#{System.unique_integer([:positive])}"

      {:scratch, scratch_enoent} =
        scratch_enoent_folder = WorkingFolder.scratch(session_id_enoent)

      on_exit(fn -> File.rm_rf(scratch_enoent) end)
      File.write!(Path.join(scratch_enoent, "a.txt"), "renamed payload")
      File.write!(Path.join(scratch_enoent, "b.txt"), "second payload")

      dest_enoent = Path.join(dir, "restore-enoent-dest")
      File.mkdir_p!(Path.join(dest_enoent, ".git"))
      {:ok, binding_enoent} = MoveBinding.pin(dest_enoent)
      canon_enoent = binding_enoent.canonical_path

      session_enoent =
        start_session(
          session_id: session_id_enoent,
          provider_opts: [working_folder: scratch_enoent_folder, project_root: scratch_enoent]
        )

      move_a_fail_b = fn src, dst ->
        case Path.basename(src) do
          "a.txt" -> File.rename(src, dst)
          "b.txt" -> {:error, :eacces}
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, :eacces}, ^canon_enoent}} =
               ProjectMove.execute_move_io(
                 session_enoent,
                 scratch_enoent_folder,
                 binding_enoent.target,
                 true,
                 move_binding: binding_enoent,
                 session_id: session_id_enoent,
                 move_fn: move_a_fail_b,
                 restore_fn: fn _dst, _src -> {:error, :enoent} end
               )

      assert File.read!(Path.join(canon_enoent, "a.txt")) == "renamed payload"

      assert Session.working_folder(session_enoent) ==
               {:unavailable, {:interrupted_move, scratch_enoent, canon_enoent}}
    end

    test "persists transfer_pending checkpoint before moving files and detects interrupted mid-transfer reopen",
         %{tmp_dir: dir} do
      session_id = "session-interrupted-transfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-interrupted-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "a.txt"), "moved half")
      File.write!(Path.join(scratch_dir, "b.txt"), "unmoved half")

      target = Path.join(dir, "interrupted-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before interrupted transfer")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      parent = self()

      rollback_path =
        Path.join([
          SessionStore.sessions_dir(store_dir),
          ".folder_rollback",
          "#{session_id}.json"
        ])

      interrupt_mid_transfer = fn src, dst ->
        case Path.basename(src) do
          "a.txt" ->
            assert File.exists?(rollback_path)
            :ok = File.rename(src, dst)
            send(parent, :moved_first_entry)

            receive do
              :resume -> :ok
            end

          "b.txt" ->
            File.rename(src, dst)
        end
      end

      mover =
        spawn(fn ->
          ProjectMove.execute_move_io(
            session,
            scratch,
            binding.target,
            true,
            move_binding: binding,
            session_id: session_id,
            move_fn: interrupt_mid_transfer
          )
        end)

      assert_receive :moved_first_entry

      # Simulate process crash/kill mid-transfer after a.txt moved and b.txt stayed in scratch.
      Process.exit(mover, :kill)
      ref_session = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^ref_session, :process, ^session, _}

      assert File.read!(Path.join(canon_target, "a.txt")) == "moved half"
      assert File.read!(Path.join(scratch_dir, "b.txt")) == "unmoved half"

      expected_info = %{
        source_dir: scratch_dir,
        target_dir: canon_target,
        entries: ["a.txt", "b.txt"]
      }

      assert {:ok, record} = SessionStore.load_recoverable(session_id, store_dir)

      assert record.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_dir,
               "target" => canon_target
             }

      assert [%{id: ^session_id}] = SessionStore.list(store_dir)
      assert [{:conversation, %{id: ^session_id}}] = SessionStore.list_recoverable(store_dir)
      assert {:ok, :resumable} = SessionStore.scratch_cleanup_status(scratch_dir, store_dir)

      assert {:error, {:interrupted_folder_transfer, ^expected_info}} =
               SessionStore.save(record, store_dir)

      assert ProjectMove.format_error({:interrupted_folder_transfer, expected_info}) =~
               Minga.Project.collapse_home(canon_target)

      reopened =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, dir}, project_root: dir]
        )

      assert :ok = Session.load_session(reopened, session_id)

      assert Session.working_folder(reopened) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon_target}}

      assert WorkingFolder.read_only?(Session.working_folder(reopened))

      assert {:error, {:conversation_read_only, refusal}} =
               Session.send_prompt(reopened, "Blocked")

      assert refusal =~ Minga.Project.collapse_home(scratch_dir)
      assert refusal =~ Minga.Project.collapse_home(canon_target)
    end

    test "propagates :retain_target from non-dir :delete_failed rm_rf error and staged copy cleanup failure",
         %{tmp_dir: dir} do
      # Case 1: non-directory :delete_failed entry fails rm_rf_fn.(dst) during rollback.
      session_id_nondir = "session-nondir-rm-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_nd} = scratch_nd_folder = WorkingFolder.scratch(session_id_nondir)
      on_exit(fn -> File.rm_rf(scratch_nd) end)
      File.write!(Path.join(scratch_nd, "file.txt"), "payload")

      dest_nd = Path.join(dir, "nondir-rm-fail-dest")
      File.mkdir_p!(Path.join(dest_nd, ".git"))
      {:ok, binding_nd} = MoveBinding.pin(dest_nd)
      canon_nd = binding_nd.canonical_path

      session_nd =
        start_session(
          session_id: session_id_nondir,
          provider_opts: [working_folder: scratch_nd_folder, project_root: scratch_nd]
        )

      rm_fail_both = fn path ->
        cond do
          Path.basename(path) == "file.txt" and String.starts_with?(path, scratch_nd) ->
            {:error, :eacces, path}

          Path.basename(path) == "file.txt" and String.starts_with?(path, canon_nd) ->
            {:error, :eperm, path}

          true ->
            File.rm_rf(path)
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, {:eacces, _}}, ^canon_nd}} =
               ProjectMove.execute_move_io(
                 session_nd,
                 scratch_nd_folder,
                 binding_nd.target,
                 true,
                 move_binding: binding_nd,
                 session_id: session_id_nondir,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_fail_both
               )

      assert File.read!(Path.join(canon_nd, "file.txt")) == "payload"
      assert File.read!(Path.join(scratch_nd, "file.txt")) == "payload"

      assert Session.working_folder(session_nd) ==
               {:unavailable, {:interrupted_move, scratch_nd, canon_nd}}

      # Case 2: staged :exdev copy fails after cp_r and rm_rf_fn fails removing the staged directory/file.
      session_id_stage = "session-stage-cleanup-fail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_st} = scratch_st_folder = WorkingFolder.scratch(session_id_stage)
      on_exit(fn -> File.rm_rf(scratch_st) end)
      File.write!(Path.join(scratch_st, "payload.txt"), "staged payload")

      dest_st = Path.join(dir, "stage-cleanup-fail-dest")
      File.mkdir_p!(Path.join(dest_st, ".git"))
      {:ok, binding_st} = MoveBinding.pin(dest_st)
      canon_st = binding_st.canonical_path

      session_st =
        start_session(
          session_id: session_id_stage,
          provider_opts: [working_folder: scratch_st_folder, project_root: scratch_st]
        )

      cp_then_collide = fn src, stage ->
        with {:ok, files} <- File.cp_r(src, stage) do
          File.write!(Path.join(canon_st, "payload.txt"), "concurrent collision")
          {:ok, files}
        end
      end

      rm_fail_stage = fn path ->
        if String.contains?(Path.basename(path), ".minga-move-stage-") do
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error,
              {:retain_target_failure, {:staged_cleanup_failed, stage_path, {:collision, _}},
               ^canon_st}} =
               result_st =
               ProjectMove.execute_move_io(
                 session_st,
                 scratch_st_folder,
                 binding_st.target,
                 true,
                 move_binding: binding_st,
                 session_id: session_id_stage,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: cp_then_collide,
                 rm_rf_fn: rm_fail_stage
               )

      assert File.read!(stage_path) == "staged payload"

      assert ProjectMove.format_error(elem(result_st, 1)) =~
               Minga.Project.collapse_home(stage_path)

      assert Session.working_folder(session_st) ==
               {:unavailable, {:interrupted_move, scratch_st, canon_st}}
    end

    test "retaining files on :retain_target rollback keeps transfer_pending checkpoint across successful compensating saves",
         %{tmp_dir: dir} do
      # Case 1: verify_persisted_folder_commit rejects late swap after candidate write,
      # rollback_with_transfer hits :retain_target, and compensating save succeeds (:ok);
      # live session locks into :interrupted_move and reopen preserves read-only recovery state.
      session_id_a = "session-retain-keeps-tp-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      store_dir = Path.join(dir, "store-retain-keeps-tp-#{System.unique_integer([:positive])}")
      aside_a = Path.join(dir, "retain-tp-aside-a")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_a) end)
      on_exit(fn -> File.rm_rf(aside_a) end)
      File.write!(Path.join(scratch_a, "payload.txt"), "stuck at dest")

      dest_a = Path.join(dir, "retain-tp-dest-a")
      File.mkdir_p!(Path.join(dest_a, ".git"))
      {:ok, binding_a} = MoveBinding.pin(dest_a)
      canon_a = binding_a.canonical_path

      arm_late_dest_swap? = :atomics.new(1, [])

      injector_a = fn
        :after_session_snapshot_rename ->
          if :atomics.compare_exchange(arm_late_dest_swap?, 1, 1, 2) == :ok do
            File.rename!(canon_a, aside_a)
            File.mkdir_p!(Path.join(canon_a, ".git"))
          end

          :ok

        _other ->
          :ok
      end

      session_a =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_a,
          session_store_fault_injector: injector_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      Session.subscribe(session_a)
      assert :ok = Session.send_prompt(session_a, "Initial saved turn")
      assert_receive {:agent_event, ^session_a, {:status_changed, :idle}}

      move_arm_swap = fn src, dst ->
        res = File.rename(src, dst)
        :atomics.put(arm_late_dest_swap?, 1, 1)
        res
      end

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_a}} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a,
                 move_fn: move_arm_swap
               )

      assert Session.working_folder(session_a) ==
               {:unavailable, {:interrupted_move, scratch_a, canon_a}}

      stop_and_wait(session_a)

      assert {:ok, record_a} = SessionStore.load_recoverable(session_id_a, store_dir)

      assert record_a.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_a,
               "target" => canon_a
             }

      # Case 2: compensate_unreadable_final_commit saves restored (:ok) BEFORE rollback_with_transfer,
      # then rollback_with_transfer hits :retain_target; checkpoint with transfer_pending must survive.
      session_id_b = "session-comp-retain-keeps-tp-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      aside_b = Path.join(dir, "retain-tp-aside-b")
      on_exit(fn -> File.rm_rf(scratch_b) end)
      on_exit(fn -> File.rm_rf(aside_b) end)
      File.write!(Path.join(scratch_b, "payload-b.txt"), "stuck at dest b")

      dest_b = Path.join(dir, "retain-tp-dest-b")
      File.mkdir_p!(Path.join(dest_b, ".git"))
      {:ok, binding_b} = MoveBinding.pin(dest_b)
      canon_b = binding_b.canonical_path

      arm_final_uncertain_b? = :atomics.new(1, [])
      block_sync_once_b? = :atomics.new(1, [])
      rename_count_b = :atomics.new(1, [])

      injector_b = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_uncertain_b?, 1) == 1 do
            if :atomics.add_get(rename_count_b, 1, 1) == 2 do
              :atomics.put(block_sync_once_b?, 1, 1)
              {:error, :final_sync_fault}
            else
              :ok
            end
          else
            :ok
          end

        :before_session_snapshot_recovery_sync ->
          if :atomics.compare_exchange(block_sync_once_b?, 1, 1, 2) == :ok do
            # Swap destination right before unreadable recovery triggers compensation so
            # compensate_unreadable_final_commit saves restored (:ok) and then hits :retain_target.
            File.rename!(canon_b, aside_b)
            File.mkdir_p!(Path.join(canon_b, ".git"))
            {:error, :recovery_sync_unavailable}
          else
            :ok
          end

        _other ->
          :ok
      end

      session_b =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_b,
          session_store_fault_injector: injector_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      Session.subscribe(session_b)
      assert :ok = Session.send_prompt(session_b, "Initial saved turn b")
      assert_receive {:agent_event, ^session_b, {:status_changed, :idle}}

      :atomics.put(arm_final_uncertain_b?, 1, 1)

      assert {:error,
              {:retain_target_failure, {:snapshot_commit_uncertain, :final_sync_fault}, ^canon_b}} =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b
               )

      stop_and_wait(session_b)

      assert {:ok, record_b} = SessionStore.load_recoverable(session_id_b, store_dir)

      assert record_b.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_b,
               "target" => canon_b
             }
    end

    test "newly created empty project is kept on :folder_commit_uncertain and :session_outcome_lost",
         %{tmp_dir: dir} do
      # Case 1: empty newly created destination on :folder_commit_uncertain keeps canonical/.git.
      session_id_a = "session-empty-uncertain-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      store_dir = Path.join(dir, "store-empty-uncertain-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_a) end)

      target_a = Path.join(dir, "empty-uncertain-project")
      {:ok, binding_a} = MoveBinding.pin(target_a)
      canon_a = binding_a.canonical_path

      arm_final_a? = :atomics.new(1, [])
      block_recovery_a? = :atomics.new(1, [])
      rename_count_a = :atomics.new(1, [])

      injector_a = fn
        :before_session_snapshot_rename ->
          if :atomics.compare_exchange(block_recovery_a?, 1, 2, 0) == :ok do
            {:error, :compensating_save_failed}
          else
            :ok
          end

        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_a?, 1) == 1 do
            if :atomics.add_get(rename_count_a, 1, 1) == 2 do
              :atomics.put(block_recovery_a?, 1, 1)
              {:error, :final_post_rename_fault}
            else
              :ok
            end
          else
            :ok
          end

        :before_session_snapshot_recovery_sync ->
          if :atomics.compare_exchange(block_recovery_a?, 1, 1, 2) == :ok do
            {:error, :recovery_sync_unavailable}
          else
            :ok
          end

        _other ->
          :ok
      end

      session_a =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_a,
          session_store_fault_injector: injector_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      Session.subscribe(session_a)
      assert :ok = Session.send_prompt(session_a, "Initial empty turn")
      assert_receive {:agent_event, ^session_a, {:status_changed, :idle}}

      :atomics.put(arm_final_a?, 1, 1)

      assert {:error,
              {:folder_commit_uncertain, ^canon_a,
               {:snapshot_commit_uncertain, :final_post_rename_fault}, :compensating_save_failed}} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a
               )

      assert File.dir?(canon_a)
      assert File.dir?(Path.join(canon_a, ".git"))
      assert Session.working_folder(session_a) == {:unavailable, {:uncertain_move, canon_a}}
      stop_and_wait(session_a)

      # Case 2: empty newly created destination when session dies mid-commit keeps canonical/.git.
      session_id_b = "session-empty-lost-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      on_exit(fn -> File.rm_rf(scratch_b) end)

      target_b = Path.join(dir, "empty-lost-project")
      {:ok, binding_b} = MoveBinding.pin(target_b)
      canon_b = binding_b.canonical_path

      kill_on_commit? = :atomics.new(1, [])

      injector_b = fn
        :before_session_snapshot_rename ->
          if :atomics.compare_exchange(kill_on_commit?, 1, 1, 2) == :ok do
            Process.exit(self(), :kill)
          end

          :ok

        _other ->
          :ok
      end

      session_b =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_b,
          session_store_fault_injector: injector_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      Session.subscribe(session_b)
      assert :ok = Session.send_prompt(session_b, "Initial turn before crash")
      assert_receive {:agent_event, ^session_b, {:status_changed, :idle}}

      :atomics.put(kill_on_commit?, 1, 1)

      assert {:error, {:session_outcome_lost, ^canon_b, {:killed, _}}} =
               result_b =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b
               )

      assert ProjectMove.format_error(elem(result_b, 1)) =~ Minga.Project.collapse_home(canon_b)
      assert File.ls!(canon_b) == [".git"]
    end

    test "frozen scratch manifest rejects unexpected new files and unreadable scratch directories cleanly",
         %{tmp_dir: dir} do
      # Case 1: unexpected file created in scratch_dir after manifest freeze rolls back frozen entry.
      session_id_a = "session-frozen-unexpected-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      on_exit(fn -> File.rm_rf(scratch_a) end)
      File.write!(Path.join(scratch_a, "first.txt"), "frozen entry")

      dest_a = Path.join(dir, "frozen-unexpected-dest")
      File.mkdir_p!(Path.join(dest_a, ".git"))
      {:ok, binding_a} = MoveBinding.pin(dest_a)
      canon_a = binding_a.canonical_path

      session_a =
        start_session(
          session_id: session_id_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      spawn_late_file = fn src, dst ->
        with :ok <- File.rename(src, dst) do
          File.write!(Path.join(scratch_a, "late-comer.txt"), "appeared after freeze")
        end
      end

      assert {:error, {:file_move_failed, ^scratch_a, {:unexpected_entries, ["late-comer.txt"]}}} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a,
                 move_fn: spawn_late_file
               )

      assert File.read!(Path.join(scratch_a, "first.txt")) == "frozen entry"
      assert File.read!(Path.join(scratch_a, "late-comer.txt")) == "appeared after freeze"
      refute File.exists?(Path.join(canon_a, "first.txt"))
      assert Session.working_folder(session_a) == scratch_a_folder

      # Case 2: :exdev copy syncs nested subdirectories, regular files, and symlinks before deleting src.
      session_id_b = "session-exdev-sync-tree-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      on_exit(fn -> File.rm_rf(scratch_b) end)

      nested = Path.join(scratch_b, "sub/deep")
      File.mkdir_p!(nested)
      File.write!(Path.join(nested, "data.txt"), "synced payload")
      File.ln_s!("data.txt", Path.join(nested, "link.txt"))

      dest_b = Path.join(dir, "exdev-sync-dest")
      File.mkdir_p!(Path.join(dest_b, ".git"))
      {:ok, binding_b} = MoveBinding.pin(dest_b)
      canon_b = binding_b.canonical_path

      session_b =
        start_session(
          session_id: session_id_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      assert {:ok, ^canon_b, false, true} =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: &File.rm_rf/1
               )

      assert File.read!(Path.join(canon_b, "sub/deep/data.txt")) == "synced payload"
      assert File.read_link!(Path.join(canon_b, "sub/deep/link.txt")) == "data.txt"
      refute File.exists?(scratch_b)
      assert Session.working_folder(session_b) == {:project, canon_b}

      # Case 3: unreadable scratch_dir surfaces {:file_move_failed, dir, reason} instead of collapsing to nil.
      session_id_c = "session-frozen-unreadable-#{System.unique_integer([:positive])}"
      {:scratch, scratch_c} = scratch_c_folder = WorkingFolder.scratch(session_id_c)

      on_exit(fn ->
        _ = File.chmod(scratch_c, 0o700)
        File.rm_rf(scratch_c)
      end)

      dest_c = Path.join(dir, "frozen-unreadable-dest")
      {:ok, binding_c} = MoveBinding.pin(dest_c)
      canon_c = binding_c.canonical_path

      session_c =
        start_session(
          session_id: session_id_c,
          provider_opts: [working_folder: scratch_c_folder, project_root: scratch_c]
        )

      File.chmod!(scratch_c, 0o000)

      if match?({:error, :eacces}, File.ls(scratch_c)) do
        assert {:error, {:file_move_failed, ^scratch_c, :eacces}} =
                 ProjectMove.execute_move_io(
                   session_c,
                   scratch_c_folder,
                   binding_c.target,
                   true,
                   move_binding: binding_c,
                   session_id: session_id_c
                 )

        refute File.exists?(canon_c)
        assert Session.working_folder(session_c) == scratch_c_folder
      end
    end

    test "post-final-save destination swap and stale uncertain commit reject completion and stay recoverable",
         %{tmp_dir: dir} do
      # Case 1: destination swaps AFTER persist_session_transition(noticed) before completion.
      session_id_a = "session-post-final-swap-#{System.unique_integer([:positive])}"
      {:scratch, scratch_a} = scratch_a_folder = WorkingFolder.scratch(session_id_a)
      store_dir = Path.join(dir, "store-post-final-swap-#{System.unique_integer([:positive])}")
      aside_a = Path.join(dir, "post-final-aside")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_a) end)
      on_exit(fn -> File.rm_rf(aside_a) end)
      File.write!(Path.join(scratch_a, "payload.txt"), "keep safe")

      dest_a = Path.join(dir, "post-final-dest")
      File.mkdir_p!(Path.join(dest_a, ".git"))
      {:ok, binding_a} = MoveBinding.pin(dest_a)
      canon_a = binding_a.canonical_path

      arm_final_swap? = :atomics.new(1, [])
      rename_count_a = :atomics.new(1, [])

      injector_a = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_swap?, 1) == 1 do
            if :atomics.add_get(rename_count_a, 1, 1) == 2 do
              File.rename!(canon_a, aside_a)
              File.mkdir_p!(Path.join(canon_a, ".git"))
            end
          end

          :ok

        _other ->
          :ok
      end

      session_a =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_a,
          session_store_fault_injector: injector_a,
          provider_opts: [working_folder: scratch_a_folder, project_root: scratch_a]
        )

      Session.subscribe(session_a)
      assert :ok = Session.send_prompt(session_a, "Initial saved turn")
      assert_receive {:agent_event, ^session_a, {:status_changed, :idle}}

      :atomics.put(arm_final_swap?, 1, 1)

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_a}} =
               ProjectMove.execute_move_io(
                 session_a,
                 scratch_a_folder,
                 binding_a.target,
                 true,
                 move_binding: binding_a,
                 session_id: session_id_a
               )

      refute_receive {:agent_event, ^session_a, {:working_folder_changed, _, _}}, 0
      assert File.read!(Path.join(aside_a, "payload.txt")) == "keep safe"

      assert Session.working_folder(session_a) ==
               {:unavailable, {:interrupted_move, scratch_a, canon_a}}

      stop_and_wait(session_a)
      assert {:ok, reopened_a} = SessionStore.load_recoverable(session_id_a, store_dir)

      assert reopened_a.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_a,
               "target" => canon_a
             }

      # Case 2: uncertain final commit rejects empty newly created destination swapped before recovery check.
      session_id_b = "session-uncertain-swapped-#{System.unique_integer([:positive])}"
      {:scratch, scratch_b} = scratch_b_folder = WorkingFolder.scratch(session_id_b)
      aside_b = Path.join(dir, "uncertain-swapped-aside")
      on_exit(fn -> File.rm_rf(scratch_b) end)
      on_exit(fn -> File.rm_rf(aside_b) end)

      target_b = Path.join(dir, "uncertain-swapped-new")
      {:ok, binding_b} = MoveBinding.pin(target_b)
      canon_b = binding_b.canonical_path

      arm_final_uncertain_b? = :atomics.new(1, [])
      rename_count_b = :atomics.new(1, [])

      injector_b = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_final_uncertain_b?, 1) == 1 do
            if :atomics.add_get(rename_count_b, 1, 1) == 2 do
              File.rename!(canon_b, aside_b)
              File.mkdir_p!(Path.join(canon_b, ".git"))
              {:error, :final_sync_fault}
            else
              :ok
            end
          else
            :ok
          end

        _other ->
          :ok
      end

      session_b =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id_b,
          session_store_fault_injector: injector_b,
          provider_opts: [working_folder: scratch_b_folder, project_root: scratch_b]
        )

      Session.subscribe(session_b)
      assert :ok = Session.send_prompt(session_b, "Initial turn b")
      assert_receive {:agent_event, ^session_b, {:status_changed, :idle}}

      :atomics.put(arm_final_uncertain_b?, 1, 1)

      assert {:error, {:snapshot_commit_uncertain, :final_sync_fault}} =
               ProjectMove.execute_move_io(
                 session_b,
                 scratch_b_folder,
                 binding_b.target,
                 true,
                 move_binding: binding_b,
                 session_id: session_id_b
               )

      refute_receive {:agent_event, ^session_b, {:working_folder_changed, _, _}}, 0
      assert Session.working_folder(session_b) == scratch_b_folder
      stop_and_wait(session_b)
      assert {:ok, reopened_b} = SessionStore.load_recoverable(session_id_b, store_dir)
      assert reopened_b.stored_working_folder == WorkingFolder.stored(scratch_b_folder)
    end

    test "concurrent recreation of src filename during rollback retains target and preserves both versions",
         %{tmp_dir: dir} do
      session_id = "session-recreate-src-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "a.txt"), "original moved content")
      File.write!(Path.join(scratch_dir, "b.txt"), "failing entry")

      dest = Path.join(dir, "recreate-src-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon_dest = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      move_and_recreate_src = fn src, dst ->
        case Path.basename(src) do
          "a.txt" ->
            :ok = File.rename(src, dst)
            # Concurrent save recreates a.txt in scratch while original sits at dst.
            File.write!(src, "concurrent recreated content")

          "b.txt" ->
            {:error, :eacces}
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, :eacces}, ^canon_dest}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: move_and_recreate_src
               )

      assert File.read!(Path.join(scratch_dir, "a.txt")) == "concurrent recreated content"
      assert File.read!(Path.join(canon_dest, "a.txt")) == "original moved content"

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon_dest}}
    end

    test "cross-volume rollback syncs restored files before deleting dst and verifies origin session identity",
         %{tmp_dir: dir} do
      # Case 1: :exdev fallback in restore_renamed_entry syncs src before deleting dst,
      # and forward multi-segment creation without scratch files syncs parent chain.
      session_id_sync = "session-exdev-rb-sync-#{System.unique_integer([:positive])}"
      {:scratch, scratch_sync} = scratch_sync_folder = WorkingFolder.scratch(session_id_sync)
      on_exit(fn -> File.rm_rf(scratch_sync) end)
      File.write!(Path.join(scratch_sync, "a.txt"), "keep durable")
      File.write!(Path.join(scratch_sync, "b.txt"), "trigger fail")

      dest_sync = Path.join(dir, "exdev-rb-sync-dest")
      File.mkdir_p!(Path.join(dest_sync, ".git"))
      {:ok, binding_sync} = MoveBinding.pin(dest_sync)
      canon_sync = binding_sync.canonical_path

      session_sync =
        start_session(
          session_id: session_id_sync,
          provider_opts: [working_folder: scratch_sync_folder, project_root: scratch_sync]
        )

      move_a_fail_b = fn src, dst ->
        case Path.basename(src) do
          "a.txt" -> File.rename(src, dst)
          "b.txt" -> {:error, :eio}
        end
      end

      test_pid = self()

      tracking_rm_dst = fn path ->
        send(
          test_pid,
          {:deleting_dst_after_restore, File.read!(Path.join(scratch_sync, "a.txt"))}
        )

        File.rm_rf(path)
      end

      assert {:error, {:file_move_failed, _, :eio}} =
               ProjectMove.execute_move_io(
                 session_sync,
                 scratch_sync_folder,
                 binding_sync.target,
                 true,
                 move_binding: binding_sync,
                 session_id: session_id_sync,
                 move_fn: move_a_fail_b,
                 restore_fn: fn _dst, _src -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: tracking_rm_dst
               )

      assert_receive {:deleting_dst_after_restore, "keep durable"}
      assert File.read!(Path.join(scratch_sync, "a.txt")) == "keep durable"
      refute File.exists?(Path.join(canon_sync, "a.txt"))

      # Case 2: Session GenServer adopting a new conversation mid-move rejects stale move before mutation.
      session_id_adopt = "session-adopt-guard-#{System.unique_integer([:positive])}"
      {:scratch, scratch_adopt} = scratch_adopt_folder = WorkingFolder.scratch(session_id_adopt)
      on_exit(fn -> File.rm_rf(scratch_adopt) end)

      target_adopt = Path.join(dir, "adopt-guard-dest")
      File.mkdir_p!(Path.join(target_adopt, ".git"))
      {:ok, binding_adopt} = MoveBinding.pin(target_adopt)
      canon_adopt = binding_adopt.canonical_path

      session_adopt =
        start_session(
          session_id: session_id_adopt,
          provider_opts: [working_folder: scratch_adopt_folder, project_root: scratch_adopt]
        )

      # Replace the conversation inside the same Session GenServer before move execution runs.
      assert :ok = Session.new_session(session_adopt)
      replacement_id = Session.session_id(session_adopt)
      refute replacement_id == session_id_adopt

      assert {:error, :session_changed} =
               ProjectMove.execute_move_io(
                 session_adopt,
                 scratch_adopt_folder,
                 binding_adopt.target,
                 false,
                 move_binding: binding_adopt,
                 session_id: session_id_adopt
               )

      # Even direct Session.change_working_folder with expected_session_id/expected_source refuses cleanly.
      assert {:error, :session_changed} =
               Session.change_working_folder(
                 session_adopt,
                 {:project, canon_adopt},
                 expected_session_id: session_id_adopt,
                 expected_source: scratch_adopt_folder
               )

      assert Session.session_id(session_adopt) == replacement_id
      assert Session.working_folder(session_adopt) == scratch_adopt_folder
    end

    test "empty-scratch move persists destination_binding checkpoint so post-final-save swap never settles cleanly on reopen",
         %{tmp_dir: dir} do
      session_id = "session-empty-dest-binding-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-empty-dest-#{System.unique_integer([:positive])}")
      aside_dir = Path.join(dir, "aside-empty-dest")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      on_exit(fn -> File.rm_rf(aside_dir) end)

      target = Path.join(dir, "empty-dest-target")
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, binding} = MoveBinding.pin(target)
      canon = binding.canonical_path

      arm_block_remove? = :atomics.new(1, [])

      injector = fn
        :before_folder_rollback_remove ->
          if :atomics.get(arm_block_remove?, 1) == 1, do: {:error, :eacces}, else: :ok

        _other ->
          :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before empty move")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      :atomics.put(arm_block_remove?, 1, 1)

      assert {:ok, ^canon, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 false,
                 move_binding: binding,
                 session_id: session_id
               )

      stop_and_wait(session)

      # Even for a folder-only move with no scratch files, the surviving checkpoint pinned
      # destination_binding. Swapping the destination directory forces interrupted recovery.
      File.rename!(canon, aside_dir)
      File.mkdir_p!(Path.join(canon, ".git"))

      assert {:ok, recovered} = SessionStore.load_recoverable(session_id, store_dir)

      assert recovered.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_dir,
               "target" => canon
             }
    end

    test "post-noticed rollback marks rollback_in_progress before restoring files so failed compensating save never reopens swapped destination",
         %{tmp_dir: dir} do
      session_id = "session-rb-in-progress-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-rb-in-progress-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "notes.txt"), "keep on scratch")

      proj_a = Path.join(dir, "rb-prog-proj-a")
      proj_b = Path.join(dir, "rb-prog-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      link = Path.join(dir, "rb-prog-alias")
      File.ln_s!(proj_a, link)
      {:ok, binding} = MoveBinding.pin(link)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)

      arm_post_noticed_swap? = :atomics.new(1, [])
      fail_compensating_save? = :atomics.new(1, [])
      rename_count = :atomics.new(1, [])

      injector = fn
        :after_session_snapshot_rename ->
          if :atomics.get(arm_post_noticed_swap?, 1) == 1 do
            if :atomics.add_get(rename_count, 1, 1) == 2 do
              # Final `noticed` write already renamed onto primary `<id>.json` with settled_move_token,
              # then destination symlink swaps before post-save validation, and compensating save fails.
              File.rm!(link)
              File.ln_s!(proj_b, link)
              :atomics.put(fail_compensating_save?, 1, 1)
            end
          end

          :ok

        :before_session_snapshot_rename ->
          if :atomics.get(fail_compensating_save?, 1) == 1 do
            {:error, :disk_full}
          else
            :ok
          end

        _other ->
          :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial saved turn")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      :atomics.put(arm_post_noticed_swap?, 1, 1)

      assert {:error, {:rollback_persist_failed, :move_target_changed, :disk_full}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id
               )

      assert File.read!(Path.join(scratch_dir, "notes.txt")) == "keep on scratch"
      refute File.exists?(Path.join(canon_a, "notes.txt"))
      stop_and_wait(session)

      # Primary on disk still holds `noticed` pointing at `canon_a` with `settled_move_token`,
      # yet `rollback_in_progress: true` forces reopen into interrupted recovery instead of `canon_a`.
      assert {:ok, primary_noticed} =
               SessionStore.load_recoverable(session_id, store_dir, ignore_folder_rollback: true)

      assert primary_noticed.stored_working_folder == WorkingFolder.stored({:project, canon_a})

      assert {:ok, reopened} = SessionStore.load_recoverable(session_id, store_dir)

      assert reopened.stored_working_folder == %{
               "kind" => "interrupted_move",
               "root" => scratch_dir,
               "target" => canon_a
             }
    end

    test "cross-volume copy verifies installed destination entry identity on delete and rollback",
         %{tmp_dir: dir} do
      # Case 1: dst swapped after copy_staged_entry before do_delete_exdev_sources preserves src
      # and returns :retain_target_failure without deleting the replacement at dst.
      session_id_del = "session-exdev-dst-swap-del-#{System.unique_integer([:positive])}"
      {:scratch, scratch_del} = scratch_del_folder = WorkingFolder.scratch(session_id_del)
      on_exit(fn -> File.rm_rf(scratch_del) end)
      File.write!(Path.join(scratch_del, "a.txt"), "original scratch payload")

      dest_del = Path.join(dir, "exdev-dst-swap-del")
      File.mkdir_p!(Path.join(dest_del, ".git"))
      {:ok, binding_del} = MoveBinding.pin(dest_del)
      canon_del = binding_del.canonical_path

      session_del =
        start_session(
          session_id: session_id_del,
          provider_opts: [working_folder: scratch_del_folder, project_root: scratch_del]
        )

      rm_after_swap_del = fn path ->
        if path == scratch_del_folder do
          File.rm_rf(path)
        else
          # Swap dst before delete_exdev_sources runs? Actually swap during cp_r? No, cp_r runs
          # before rename, and sync_directory/sync_transferred_tree runs right before delete_exdev_sources.
          File.rm_rf(path)
        end
      end

      _ = rm_after_swap_del

      # Swap a.txt at canon_del right after a.txt is copied+synced when b.txt fails or during b.txt copy.
      File.write!(Path.join(scratch_del, "b.txt"), "second payload")

      move_exdev = fn _src, _dst -> {:error, :exdev} end

      cp_swap_a_on_b = fn src, stage ->
        case Path.basename(src) do
          "a.txt" ->
            File.cp_r(src, stage)

          "b.txt" ->
            dst_a = Path.join(canon_del, "a.txt")
            File.rm!(dst_a)
            File.write!(dst_a, "externally replaced destination a.txt")
            {:error, :eio, src}
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, {:eio, _}}, ^canon_del}} =
               ProjectMove.execute_move_io(
                 session_del,
                 scratch_del_folder,
                 binding_del.target,
                 true,
                 move_binding: binding_del,
                 session_id: session_id_del,
                 move_fn: move_exdev,
                 cp_r_fn: cp_swap_a_on_b
               )

      assert File.read!(Path.join(scratch_del, "a.txt")) == "original scratch payload"
      assert File.read!(Path.join(canon_del, "a.txt")) == "externally replaced destination a.txt"

      assert Session.working_folder(session_del) ==
               {:unavailable, {:interrupted_move, scratch_del, canon_del}}

      # Case 2: dst swapped before do_delete_exdev_sources checks dst_id preserves src and returns :retain_target.
      session_id_src = "session-exdev-dst-swap-src-#{System.unique_integer([:positive])}"
      {:scratch, scratch_src} = scratch_src_folder = WorkingFolder.scratch(session_id_src)
      on_exit(fn -> File.rm_rf(scratch_src) end)
      File.write!(Path.join(scratch_src, "a.txt"), "keep source untouched")
      File.write!(Path.join(scratch_src, "b.txt"), "trigger swap")

      dest_src = Path.join(dir, "exdev-dst-swap-src")
      File.mkdir_p!(Path.join(dest_src, ".git"))
      {:ok, binding_src} = MoveBinding.pin(dest_src)
      canon_src = binding_src.canonical_path

      session_src =
        start_session(
          session_id: session_id_src,
          provider_opts: [working_folder: scratch_src_folder, project_root: scratch_src]
        )

      cp_swap_a_before_delete = fn src, stage ->
        case Path.basename(src) do
          "a.txt" ->
            File.cp_r(src, stage)

          "b.txt" ->
            # Swap a.txt at canon_src cleanly while b.txt succeeds so execution reaches do_delete_exdev_sources.
            dst_a = Path.join(canon_src, "a.txt")
            File.rm!(dst_a)
            File.write!(dst_a, "externally replaced before delete_exdev_sources")
            File.cp_r(src, stage)
        end
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, _, :destination_entry_changed},
               ^canon_src}} =
               ProjectMove.execute_move_io(
                 session_src,
                 scratch_src_folder,
                 binding_src.target,
                 true,
                 move_binding: binding_src,
                 session_id: session_id_src,
                 move_fn: move_exdev,
                 cp_r_fn: cp_swap_a_before_delete
               )

      assert File.read!(Path.join(scratch_src, "a.txt")) == "keep source untouched"

      assert File.read!(Path.join(canon_src, "a.txt")) ==
               "externally replaced before delete_exdev_sources"

      assert Session.working_folder(session_src) ==
               {:unavailable, {:interrupted_move, scratch_src, canon_src}}

      # Case 3: dst swapped mid-delete (after sync_copied_destinations) causes do_delete_exdev_sources
      # to preserve b.txt in scratch and return :retain_target without deleting the replacement at dst.
      session_id_mid = "session-exdev-dst-swap-mid-#{System.unique_integer([:positive])}"
      {:scratch, scratch_mid} = scratch_mid_folder = WorkingFolder.scratch(session_id_mid)
      on_exit(fn -> File.rm_rf(scratch_mid) end)
      File.write!(Path.join(scratch_mid, "a.txt"), "first payload")
      File.write!(Path.join(scratch_mid, "b.txt"), "keep b source untouched")

      dest_mid = Path.join(dir, "exdev-dst-swap-mid")
      File.mkdir_p!(Path.join(dest_mid, ".git"))
      {:ok, binding_mid} = MoveBinding.pin(dest_mid)
      canon_mid = binding_mid.canonical_path

      session_mid =
        start_session(
          session_id: session_id_mid,
          provider_opts: [working_folder: scratch_mid_folder, project_root: scratch_mid]
        )

      rm_swap_b_on_a = fn path ->
        result = File.rm_rf(path)

        if path == Path.join(scratch_mid, "a.txt") do
          dst_b = Path.join(canon_mid, "b.txt")
          File.rm!(dst_b)
          File.write!(dst_b, "externally replaced b.txt mid-delete")
        end

        result
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, _, :destination_entry_changed},
               ^canon_mid}} =
               ProjectMove.execute_move_io(
                 session_mid,
                 scratch_mid_folder,
                 binding_mid.target,
                 true,
                 move_binding: binding_mid,
                 session_id: session_id_mid,
                 move_fn: move_exdev,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_swap_b_on_a
               )

      assert File.read!(Path.join(scratch_mid, "b.txt")) == "keep b source untouched"

      assert File.read!(Path.join(canon_mid, "b.txt")) ==
               "externally replaced b.txt mid-delete"

      assert Session.working_folder(session_mid) ==
               {:unavailable, {:interrupted_move, scratch_mid, canon_mid}}

      # Case 4: dst replaced in the window between install rename(stage, dst) and post-rename
      # verification preserves src and returns :retain_target_failure without pinning replacement.
      session_id_win = "session-exdev-post-install-swap-#{System.unique_integer([:positive])}"
      {:scratch, scratch_win} = scratch_win_folder = WorkingFolder.scratch(session_id_win)
      on_exit(fn -> File.rm_rf(scratch_win) end)
      File.write!(Path.join(scratch_win, "a.txt"), "keep source during install swap")

      dest_win = Path.join(dir, "exdev-post-install-swap")
      File.mkdir_p!(Path.join(dest_win, ".git"))
      {:ok, binding_win} = MoveBinding.pin(dest_win)
      canon_win = binding_win.canonical_path

      session_win =
        start_session(
          session_id: session_id_win,
          provider_opts: [working_folder: scratch_win_folder, project_root: scratch_win]
        )

      install_then_swap = fn stage, dst ->
        :ok = File.rename(stage, dst)
        File.rm!(dst)
        File.write!(dst, "replacement installed in post-rename window")
        :ok
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, _, :destination_entry_changed},
               ^canon_win}} =
               ProjectMove.execute_move_io(
                 session_win,
                 scratch_win_folder,
                 binding_win.target,
                 true,
                 move_binding: binding_win,
                 session_id: session_id_win,
                 move_fn: move_exdev,
                 cp_r_fn: &File.cp_r/2,
                 install_fn: install_then_swap
               )

      assert File.read!(Path.join(scratch_win, "a.txt")) == "keep source during install swap"

      assert File.read!(Path.join(canon_win, "a.txt")) ==
               "replacement installed in post-rename window"

      assert Session.working_folder(session_win) ==
               {:unavailable, {:interrupted_move, scratch_win, canon_win}}
    end

    test "pre-persist clean rollback persists rolled_back_move_token before checkpoint cleanup so :eacces removal still reopens writable",
         %{tmp_dir: dir} do
      session_id = "session-pre-persist-eacces-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      store_dir = Path.join(dir, "store-pre-persist-eacces-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_dir)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "keep.txt"), "pre-persist rollback keep")

      proj_a = Path.join(dir, "pre-persist-proj-a")
      proj_b = Path.join(dir, "pre-persist-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      link = Path.join(dir, "pre-persist-alias")
      File.ln_s!(proj_a, link)
      {:ok, binding} = MoveBinding.pin(link)

      injector = fn
        :before_folder_rollback_remove -> {:error, :eacces}
        _other -> :ok
      end

      session =
        start_native_scratch_session(dir, store_dir,
          session_id: session_id,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Initial turn before pre-persist rollback")
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      # Swap symlink right after transfer (inside before_commit) so finalize_folder_commit
      # fails validate_move_binding_for_change before candidate persist, marks rollback_in_progress,
      # restores files, writes rolled_back_move_token, and survives :eacces checkpoint cleanup.
      swap_after_transfer = fn src, dst ->
        res = File.rename(src, dst)
        File.rm!(link)
        File.ln_s!(proj_b, link)
        res
      end

      assert {:error, :move_target_changed} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: swap_after_transfer
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "keep.txt")) == "pre-persist rollback keep"
      stop_and_wait(session)

      assert {:ok, reopened_record} = SessionStore.load_recoverable(session_id, store_dir)
      assert reopened_record.stored_working_folder == WorkingFolder.stored(scratch)

      reopened =
        start_native_scratch_session(dir, store_dir,
          provider_opts: [working_folder: {:project, dir}, project_root: dir]
        )

      assert :ok = Session.load_session(reopened, session_id)
      assert Session.working_folder(reopened) == scratch
    end

    test "cross-volume copy detects in-place source content change on same inode and preserves modified source",
         %{tmp_dir: dir} do
      session_id = "session-exdev-inplace-src-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      src_file = Path.join(scratch_dir, "notes.txt")
      File.write!(src_file, "initial bytes")

      dest = Path.join(dir, "exdev-inplace-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      cp_and_mutate_src_in_place = fn src, stage ->
        result = File.cp_r(src, stage)
        # Write in-place to the same inode after cp_r captured the initial bytes.
        {:ok, io} = :file.open(String.to_charlist(src), [:write, :raw])
        :ok = :file.write(io, "concurrent edit after copy")
        :ok = :file.close(io)
        result
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, ^src_file, :source_changed}, ^canon}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: cp_and_mutate_src_in_place
               )

      assert File.read!(src_file) == "concurrent edit after copy"
      assert File.read!(Path.join(canon, "notes.txt")) == "initial bytes"

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon}}
    end

    test "refuses moving an empty scratch conversation to a symlink alias of its own scratch directory without deleting it",
         %{tmp_dir: dir} do
      session_id = "session-self-alias-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      alias_link = Path.join(dir, "scratch-self-alias")
      File.ln_s!(scratch_dir, alias_link)

      {:ok, binding} = MoveBinding.pin(alias_link)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert {:error, :same_directory} =
               ProjectMove.prepare_move(session_id, session, alias_link, :prompt)

      assert {:error, :same_directory} =
               ProjectMove.prepare_bound_move(session_id, session, binding)

      assert {:error, :same_directory} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 false,
                 move_binding: binding,
                 session_id: session_id
               )

      assert {:error, :same_directory} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 false,
                 session_id: session_id
               )

      assert File.dir?(scratch_dir)
      assert Session.working_folder(session) == scratch
    end

    test "cross-volume copy and rollback restore preserve directory and file permission modes",
         %{tmp_dir: dir} do
      # Case 1: cross-volume (:exdev) move preserves non-default directory and file modes.
      session_id_fwd = "session-exdev-modes-fwd-#{System.unique_integer([:positive])}"
      {:scratch, scratch_fwd} = scratch_fwd_folder = WorkingFolder.scratch(session_id_fwd)
      on_exit(fn -> File.rm_rf(scratch_fwd) end)

      sub_fwd = Path.join(scratch_fwd, "sub")
      leaf_fwd = Path.join(sub_fwd, "leaf")
      File.mkdir_p!(leaf_fwd)
      script_fwd = Path.join(leaf_fwd, "run.sh")
      File.write!(script_fwd, "#!/bin/sh\necho ok\n")
      File.chmod!(script_fwd, 0o740)
      File.chmod!(leaf_fwd, 0o700)
      File.chmod!(sub_fwd, 0o750)

      dest_fwd = Path.join(dir, "exdev-modes-fwd-dest")
      File.mkdir_p!(Path.join(dest_fwd, ".git"))
      {:ok, binding_fwd} = MoveBinding.pin(dest_fwd)
      canon_fwd = binding_fwd.canonical_path

      session_fwd =
        start_session(
          session_id: session_id_fwd,
          provider_opts: [working_folder: scratch_fwd_folder, project_root: scratch_fwd]
        )

      assert {:ok, ^canon_fwd, false, true} =
               ProjectMove.execute_move_io(
                 session_fwd,
                 scratch_fwd_folder,
                 binding_fwd.target,
                 true,
                 move_binding: binding_fwd,
                 session_id: session_id_fwd,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2
               )

      assert Bitwise.band(File.lstat!(Path.join(canon_fwd, "sub")).mode, 0o777) == 0o750
      assert Bitwise.band(File.lstat!(Path.join(canon_fwd, "sub/leaf")).mode, 0o777) == 0o700

      assert Bitwise.band(File.lstat!(Path.join(canon_fwd, "sub/leaf/run.sh")).mode, 0o777) ==
               0o740

      # Case 2: cross-volume (:exdev) rollback restore preserves directory and file modes.
      session_id_rb = "session-exdev-modes-rb-#{System.unique_integer([:positive])}"
      {:scratch, scratch_rb} = scratch_rb_folder = WorkingFolder.scratch(session_id_rb)
      on_exit(fn -> File.rm_rf(scratch_rb) end)

      sub_rb = Path.join(scratch_rb, "a-sub")
      leaf_rb = Path.join(sub_rb, "leaf")
      File.mkdir_p!(leaf_rb)
      file_rb = Path.join(leaf_rb, "secret.txt")
      File.write!(file_rb, "preserve mode")
      File.chmod!(file_rb, 0o640)
      File.chmod!(leaf_rb, 0o700)
      File.chmod!(sub_rb, 0o750)
      File.write!(Path.join(scratch_rb, "z-fail.txt"), "fail")

      dest_rb = Path.join(dir, "exdev-modes-rb-dest")
      File.mkdir_p!(Path.join(dest_rb, ".git"))
      {:ok, binding_rb} = MoveBinding.pin(dest_rb)

      session_rb =
        start_session(
          session_id: session_id_rb,
          provider_opts: [working_folder: scratch_rb_folder, project_root: scratch_rb]
        )

      move_a_fail_z = fn src, dst ->
        case Path.basename(src) do
          "a-sub" -> File.rename(src, dst)
          "z-fail.txt" -> {:error, :eacces}
        end
      end

      assert {:error, {:file_move_failed, _, :eacces}} =
               ProjectMove.execute_move_io(
                 session_rb,
                 scratch_rb_folder,
                 binding_rb.target,
                 true,
                 move_binding: binding_rb,
                 session_id: session_id_rb,
                 move_fn: move_a_fail_z,
                 restore_fn: fn _dst, _src -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2
               )

      assert Bitwise.band(File.lstat!(sub_rb).mode, 0o777) == 0o750
      assert Bitwise.band(File.lstat!(leaf_rb).mode, 0o777) == 0o700
      assert Bitwise.band(File.lstat!(file_rb).mode, 0o777) == 0o640
    end

    test "cross-volume copy preserves 0o1770 sticky directory bits and fails safely when destination drops special bits",
         %{tmp_dir: dir} do
      # Case 1: cross-volume (:exdev) move preserves sticky directory mode 0o1770.
      session_id_ok = "session-sticky-ok-#{System.unique_integer([:positive])}"
      {:scratch, scratch_ok} = scratch_ok_folder = WorkingFolder.scratch(session_id_ok)
      on_exit(fn -> File.rm_rf(scratch_ok) end)

      sticky_ok = Path.join(scratch_ok, "sticky")
      File.mkdir_p!(sticky_ok)
      item_ok = Path.join(sticky_ok, "item.txt")
      File.write!(item_ok, "sticky contents")
      File.chmod!(item_ok, 0o640)
      {_, 0} = System.cmd("chmod", ["--", "1770", sticky_ok])
      assert Bitwise.band(File.lstat!(sticky_ok).mode, 0o7777) == 0o1770

      dest_ok = Path.join(dir, "sticky-dest-ok")
      File.mkdir_p!(Path.join(dest_ok, ".git"))
      {:ok, binding_ok} = MoveBinding.pin(dest_ok)
      canon_ok = binding_ok.canonical_path

      session_ok =
        start_session(
          session_id: session_id_ok,
          provider_opts: [working_folder: scratch_ok_folder, project_root: scratch_ok]
        )

      assert {:ok, ^canon_ok, false, true} =
               ProjectMove.execute_move_io(
                 session_ok,
                 scratch_ok_folder,
                 binding_ok.target,
                 true,
                 move_binding: binding_ok,
                 session_id: session_id_ok,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2
               )

      assert Bitwise.band(File.lstat!(Path.join(canon_ok, "sticky")).mode, 0o7777) == 0o1770

      assert Bitwise.band(File.lstat!(Path.join(canon_ok, "sticky/item.txt")).mode, 0o7777) ==
               0o640

      # Case 2: cross-volume (:exdev) rollback preserves sticky directory mode 0o1770.
      session_id_rb = "session-sticky-rb-#{System.unique_integer([:positive])}"
      {:scratch, scratch_rb} = scratch_rb_folder = WorkingFolder.scratch(session_id_rb)
      on_exit(fn -> File.rm_rf(scratch_rb) end)

      sticky_rb = Path.join(scratch_rb, "a-sticky")
      File.mkdir_p!(sticky_rb)
      File.write!(Path.join(sticky_rb, "item.txt"), "rollback sticky")
      {_, 0} = System.cmd("chmod", ["--", "1770", sticky_rb])
      assert Bitwise.band(File.lstat!(sticky_rb).mode, 0o7777) == 0o1770
      File.write!(Path.join(scratch_rb, "z-fail.txt"), "fail")

      dest_rb = Path.join(dir, "sticky-dest-rb")
      File.mkdir_p!(Path.join(dest_rb, ".git"))
      {:ok, binding_rb} = MoveBinding.pin(dest_rb)

      session_rb =
        start_session(
          session_id: session_id_rb,
          provider_opts: [working_folder: scratch_rb_folder, project_root: scratch_rb]
        )

      move_a_fail_z = fn src, dst ->
        case Path.basename(src) do
          "a-sticky" -> File.rename(src, dst)
          "z-fail.txt" -> {:error, :eacces}
        end
      end

      assert {:error, {:file_move_failed, _, :eacces}} =
               ProjectMove.execute_move_io(
                 session_rb,
                 scratch_rb_folder,
                 binding_rb.target,
                 true,
                 move_binding: binding_rb,
                 session_id: session_id_rb,
                 move_fn: move_a_fail_z,
                 restore_fn: fn _dst, _src -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2
               )

      assert Bitwise.band(File.lstat!(sticky_rb).mode, 0o7777) == 0o1770

      # Case 3: when destination drops special mode bits, staging fails cleanly before deleting source.
      session_id_drop = "session-sticky-drop-#{System.unique_integer([:positive])}"
      {:scratch, scratch_drop} = scratch_drop_folder = WorkingFolder.scratch(session_id_drop)
      on_exit(fn -> File.rm_rf(scratch_drop) end)

      sticky_drop = Path.join(scratch_drop, "sticky-drop")
      File.mkdir_p!(sticky_drop)
      File.write!(Path.join(sticky_drop, "item.txt"), "keep untouched")
      {_, 0} = System.cmd("chmod", ["--", "1770", sticky_drop])
      assert Bitwise.band(File.lstat!(sticky_drop).mode, 0o7777) == 0o1770

      dest_drop = Path.join(dir, "sticky-dest-drop")
      File.mkdir_p!(Path.join(dest_drop, ".git"))
      {:ok, binding_drop} = MoveBinding.pin(dest_drop)
      canon_drop = binding_drop.canonical_path

      session_drop =
        start_session(
          session_id: session_id_drop,
          provider_opts: [working_folder: scratch_drop_folder, project_root: scratch_drop]
        )

      strip_special_bits = fn path, mode ->
        File.chmod(path, Bitwise.band(mode, 0o777))
      end

      assert {:error, {:file_move_failed, ^sticky_drop, {:mode_not_preserved, _, 0o1770, 0o770}}} =
               ProjectMove.execute_move_io(
                 session_drop,
                 scratch_drop_folder,
                 binding_drop.target,
                 true,
                 move_binding: binding_drop,
                 session_id: session_id_drop,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 chmod_fn: strip_special_bits
               )

      assert Bitwise.band(File.lstat!(sticky_drop).mode, 0o7777) == 0o1770
      refute File.exists?(Path.join(canon_drop, "sticky-drop"))

      assert Enum.filter(File.ls!(canon_drop), &String.starts_with?(&1, ".minga-move-stage-")) ==
               []

      assert Session.working_folder(session_drop) == scratch_drop_folder
    end

    test "partial-directory delete rollback retains destination when surviving source file is independently edited",
         %{tmp_dir: dir} do
      session_id = "session-partial-dir-edited-src-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_subdir = Path.join(scratch_dir, "bundle")
      File.mkdir_p!(src_subdir)
      File.write!(Path.join(src_subdir, "a.txt"), "original a")
      surviving_b = Path.join(src_subdir, "b.txt")
      File.write!(surviving_b, "original b")

      dest = Path.join(dir, "partial-dir-edited-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon = binding.canonical_path

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      partial_delete_and_edit_survivor = fn path ->
        if path == src_subdir do
          File.rm!(Path.join(src_subdir, "a.txt"))
          File.write!(surviving_b, "independently edited b")
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, ^src_subdir, {:eacces, ^src_subdir}},
               ^canon}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: partial_delete_and_edit_survivor
               )

      assert File.read!(Path.join(src_subdir, "a.txt")) == "original a"
      assert File.read!(surviving_b) == "independently edited b"
      assert File.read!(Path.join(canon, "bundle/a.txt")) == "original a"
      assert File.read!(Path.join(canon, "bundle/b.txt")) == "original b"

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon}}
    end

    test "partial-directory rollback restores broadened read-only source directory modes bottom-up on merge failure",
         %{tmp_dir: dir} do
      session_id = "session-partial-dir-restore-mode-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)

      ro_dir = Path.join(scratch_dir, "ro_dir")
      ro_sub = Path.join(ro_dir, "ro_sub")
      File.mkdir_p!(ro_sub)
      File.write!(Path.join(ro_sub, "a.txt"), "restore me")
      File.write!(Path.join(ro_sub, "b.txt"), "keep me")
      File.chmod!(ro_sub, 0o500)
      File.chmod!(ro_dir, 0o555)

      on_exit(fn ->
        _ = File.chmod(ro_dir, 0o755)
        _ = File.chmod(ro_sub, 0o755)
        File.rm_rf(scratch_dir)
      end)

      dest = Path.join(dir, "partial-dir-restore-mode-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon = binding.canonical_path

      on_exit(fn ->
        _ = File.chmod(Path.join(canon, "ro_dir"), 0o755)
        _ = File.chmod(Path.join(canon, "ro_dir/ro_sub"), 0o755)
      end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      partial_delete_ro = fn path ->
        if path == ro_dir do
          File.chmod!(ro_dir, 0o755)
          File.chmod!(ro_sub, 0o700)
          File.rm!(Path.join(ro_sub, "a.txt"))
          File.chmod!(ro_sub, 0o500)
          File.chmod!(ro_dir, 0o555)
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      cp_forward_ok_fail_merge = fn src, dst ->
        if String.starts_with?(src, canon) do
          {:error, :eio, src}
        else
          File.cp_r(src, dst)
        end
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, ^ro_dir, {:eacces, ^ro_dir}}, ^canon}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: cp_forward_ok_fail_merge,
                 rm_rf_fn: partial_delete_ro
               )

      assert Bitwise.band(File.lstat!(ro_sub).mode, 0o7777) == 0o500
      assert Bitwise.band(File.lstat!(ro_dir).mode, 0o7777) == 0o555
      refute File.exists?(Path.join(ro_sub, "a.txt"))
      assert File.read!(Path.join(canon, "ro_dir/ro_sub/a.txt")) == "restore me"
    end

    test "cross-volume {:copied, ...} and non-dir :delete_failed rollbacks retain destination when surviving source is edited in place on same inode",
         %{tmp_dir: dir} do
      # Case 1: {:copied, ...} rollback detects in-place edit on surviving source inode and preserves dst.
      session_id_copied = "session-copied-inplace-rb-#{System.unique_integer([:positive])}"

      {:scratch, scratch_copied} =
        scratch_copied_folder = WorkingFolder.scratch(session_id_copied)

      on_exit(fn -> File.rm_rf(scratch_copied) end)

      src_a = Path.join(scratch_copied, "a.txt")
      File.write!(src_a, "original staged a")
      File.write!(Path.join(scratch_copied, "b.txt"), "fail copy b")

      dest_copied = Path.join(dir, "copied-inplace-rb-dest")
      File.mkdir_p!(Path.join(dest_copied, ".git"))
      {:ok, binding_copied} = MoveBinding.pin(dest_copied)
      canon_copied = binding_copied.canonical_path

      session_copied =
        start_session(
          session_id: session_id_copied,
          provider_opts: [working_folder: scratch_copied_folder, project_root: scratch_copied]
        )

      cp_edit_a_then_fail_b = fn src, stage ->
        case Path.basename(src) do
          "a.txt" ->
            File.cp_r(src, stage)

          "b.txt" ->
            {:ok, io} = :file.open(String.to_charlist(src_a), [:write, :raw])
            :ok = :file.write(io, "edited source same inode")
            :ok = :file.close(io)
            {:error, :eio, src}
        end
      end

      assert {:error, {:retain_target_failure, {:file_move_failed, _, {:eio, _}}, ^canon_copied}} =
               ProjectMove.execute_move_io(
                 session_copied,
                 scratch_copied_folder,
                 binding_copied.target,
                 true,
                 move_binding: binding_copied,
                 session_id: session_id_copied,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: cp_edit_a_then_fail_b
               )

      assert File.read!(src_a) == "edited source same inode"
      assert File.read!(Path.join(canon_copied, "a.txt")) == "original staged a"

      assert Session.working_folder(session_copied) ==
               {:unavailable, {:interrupted_move, scratch_copied, canon_copied}}

      # Case 2: non-dir :delete_failed rollback detects in-place edit on surviving source inode and preserves dst.
      session_id_del = "session-nondir-del-inplace-#{System.unique_integer([:positive])}"
      {:scratch, scratch_del} = scratch_del_folder = WorkingFolder.scratch(session_id_del)
      on_exit(fn -> File.rm_rf(scratch_del) end)

      src_del = Path.join(scratch_del, "note.txt")
      File.write!(src_del, "original staged note")

      dest_del = Path.join(dir, "nondir-del-inplace-dest")
      File.mkdir_p!(Path.join(dest_del, ".git"))
      {:ok, binding_del} = MoveBinding.pin(dest_del)
      canon_del = binding_del.canonical_path

      session_del =
        start_session(
          session_id: session_id_del,
          provider_opts: [working_folder: scratch_del_folder, project_root: scratch_del]
        )

      rm_edit_in_place_then_fail = fn path ->
        if path == src_del do
          {:ok, io} = :file.open(String.to_charlist(src_del), [:write, :raw])
          :ok = :file.write(io, "concurrently modified note")
          :ok = :file.close(io)
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, ^src_del, {:eacces, ^src_del}},
               ^canon_del}} =
               ProjectMove.execute_move_io(
                 session_del,
                 scratch_del_folder,
                 binding_del.target,
                 true,
                 move_binding: binding_del,
                 session_id: session_id_del,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: &File.cp_r/2,
                 rm_rf_fn: rm_edit_in_place_then_fail
               )

      assert File.read!(src_del) == "concurrently modified note"
      assert File.read!(Path.join(canon_del, "note.txt")) == "original staged note"

      assert Session.working_folder(session_del) ==
               {:unavailable, {:interrupted_move, scratch_del, canon_del}}
    end

    test "partial-directory rollback re-verifies dst after merge and retains both copies if dst changed during merge",
         %{tmp_dir: dir} do
      session_id = "session-partial-dir-dst-edited-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      src_subdir = Path.join(scratch_dir, "bundle")
      File.mkdir_p!(src_subdir)
      File.write!(Path.join(src_subdir, "a.txt"), "original a")
      File.write!(Path.join(src_subdir, "b.txt"), "original b")

      dest = Path.join(dir, "partial-dir-dst-edited")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, binding} = MoveBinding.pin(dest)
      canon = binding.canonical_path
      dst_b = Path.join(canon, "bundle/b.txt")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      partial_delete = fn path ->
        if path == src_subdir do
          File.rm!(Path.join(src_subdir, "a.txt"))
          {:error, :eacces, path}
        else
          File.rm_rf(path)
        end
      end

      cp_mutate_dst_during_merge = fn src, dst ->
        result = File.cp_r(src, dst)

        if String.starts_with?(src, canon) and Path.basename(src) == "a.txt" do
          File.write!(dst_b, "edited destination b during merge")
        end

        result
      end

      assert {:error,
              {:retain_target_failure, {:file_move_failed, ^src_subdir, {:eacces, ^src_subdir}},
               ^canon}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 binding.target,
                 true,
                 move_binding: binding,
                 session_id: session_id,
                 move_fn: fn _src, _dst -> {:error, :exdev} end,
                 cp_r_fn: cp_mutate_dst_during_merge,
                 rm_rf_fn: partial_delete
               )

      assert File.read!(Path.join(src_subdir, "a.txt")) == "original a"
      assert File.read!(Path.join(src_subdir, "b.txt")) == "original b"
      assert File.read!(Path.join(canon, "bundle/a.txt")) == "original a"
      assert File.read!(dst_b) == "edited destination b during merge"

      assert Session.working_folder(session) ==
               {:unavailable, {:interrupted_move, scratch_dir, canon}}
    end

    test "Session refuses to reverse transferred files when rollback checkpoint is missing or token differs",
         %{tmp_dir: dir} do
      # Case 1: missing checkpoint prevents file reversal and retains destination.
      id_missing = "session-mark-rb-missing-#{System.unique_integer([:positive])}"
      {:scratch, scratch_m} = scratch_m_folder = WorkingFolder.scratch(id_missing)
      store_m = Path.join(dir, "store-mark-rb-missing-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_m)
      on_exit(fn -> File.rm_rf(scratch_m) end)

      File.write!(Path.join(scratch_m, "a.txt"), "stay in destination when missing")

      dest_m = Path.join(dir, "dest-mark-rb-missing")
      other_m = Path.join(dir, "other-mark-rb-missing")
      File.mkdir_p!(Path.join(dest_m, ".git"))
      File.mkdir_p!(Path.join(other_m, ".git"))
      link_m = Path.join(dir, "link-mark-rb-missing")
      File.ln_s!(dest_m, link_m)
      {:ok, binding_m} = MoveBinding.pin(link_m)
      canon_m = binding_m.canonical_path

      session_m =
        start_native_scratch_session(dir, store_m,
          session_id: id_missing,
          provider_opts: [working_folder: scratch_m_folder, project_root: scratch_m]
        )

      Session.subscribe(session_m)
      assert :ok = Session.send_prompt(session_m, "Turn before missing rollback checkpoint")
      assert_receive {:agent_event, ^session_m, {:status_changed, :idle}}

      rb_path_m =
        Path.join([SessionStore.sessions_dir(store_m), ".folder_rollback", "#{id_missing}.json"])

      move_and_delete_checkpoint = fn src, dst ->
        res = File.rename(src, dst)
        File.rm!(rb_path_m)
        File.rm!(link_m)
        File.ln_s!(other_m, link_m)
        res
      end

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_m}} =
               ProjectMove.execute_move_io(
                 session_m,
                 scratch_m_folder,
                 binding_m.target,
                 true,
                 move_binding: binding_m,
                 session_id: id_missing,
                 move_fn: move_and_delete_checkpoint
               )

      assert File.read!(Path.join(canon_m, "a.txt")) == "stay in destination when missing"
      refute File.exists?(Path.join(scratch_m, "a.txt"))

      assert Session.working_folder(session_m) ==
               {:unavailable, {:interrupted_move, scratch_m, canon_m}}

      # Case 2: mismatched rollback_token in checkpoint prevents file reversal and retains destination.
      id_mismatch = "session-mark-rb-mismatch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_mm} = scratch_mm_folder = WorkingFolder.scratch(id_mismatch)
      store_mm = Path.join(dir, "store-mark-rb-mismatch-#{System.unique_integer([:positive])}")
      File.mkdir_p!(store_mm)
      on_exit(fn -> File.rm_rf(scratch_mm) end)

      File.write!(Path.join(scratch_mm, "a.txt"), "stay in destination when mismatched")

      dest_mm = Path.join(dir, "dest-mark-rb-mismatch")
      other_mm = Path.join(dir, "other-mark-rb-mismatch")
      File.mkdir_p!(Path.join(dest_mm, ".git"))
      File.mkdir_p!(Path.join(other_mm, ".git"))
      link_mm = Path.join(dir, "link-mark-rb-mismatch")
      File.ln_s!(dest_mm, link_mm)
      {:ok, binding_mm} = MoveBinding.pin(link_mm)
      canon_mm = binding_mm.canonical_path

      session_mm =
        start_native_scratch_session(dir, store_mm,
          session_id: id_mismatch,
          provider_opts: [working_folder: scratch_mm_folder, project_root: scratch_mm]
        )

      Session.subscribe(session_mm)
      assert :ok = Session.send_prompt(session_mm, "Turn before mismatched rollback checkpoint")
      assert_receive {:agent_event, ^session_mm, {:status_changed, :idle}}

      rb_path_mm =
        Path.join([
          SessionStore.sessions_dir(store_mm),
          ".folder_rollback",
          "#{id_mismatch}.json"
        ])

      move_and_overwrite_checkpoint = fn src, dst ->
        res = File.rename(src, dst)

        File.write!(
          rb_path_mm,
          JSON.encode!(%{"rollback_token" => "wrong-token", "no_previous_record" => true})
        )

        File.rm!(link_mm)
        File.ln_s!(other_mm, link_mm)
        res
      end

      assert {:error, {:retain_target_failure, :move_target_changed, ^canon_mm}} =
               ProjectMove.execute_move_io(
                 session_mm,
                 scratch_mm_folder,
                 binding_mm.target,
                 true,
                 move_binding: binding_mm,
                 session_id: id_mismatch,
                 move_fn: move_and_overwrite_checkpoint
               )

      assert File.read!(Path.join(canon_mm, "a.txt")) == "stay in destination when mismatched"
      refute File.exists?(Path.join(scratch_mm, "a.txt"))

      assert Session.working_folder(session_mm) ==
               {:unavailable, {:interrupted_move, scratch_mm, canon_mm}}
    end
  end
end
