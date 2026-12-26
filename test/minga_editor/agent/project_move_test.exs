defmodule MingaEditor.Agent.ProjectMoveTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias Minga.Project
  alias Minga.Session.ReviewIndex
  alias Minga.Session.Swap.Recovery
  alias Minga.Test.Call
  alias Minga.Test.SessionMockProvider
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionRestartedEvent
  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.Tools
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Launchpad
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.NewProjectModal
  alias MingaEditor.Input.Router
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.ModalOverlay.Conflict
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.TabWorkflow
  alias MingaEditor.UI.NotificationCenter
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @moduletag :tmp_dir

  defmodule PostCommitHookProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider

    @impl MingaAgent.Provider
    def start_link(opts) do
      if hook = Keyword.get(opts, :on_start), do: hook.(opts)
      SessionMockProvider.start_link(opts)
    end

    @impl MingaAgent.Provider
    defdelegate send_prompt(pid, request), to: SessionMockProvider

    @impl MingaAgent.Provider
    defdelegate continue(pid, request), to: SessionMockProvider

    @impl MingaAgent.Provider
    defdelegate abort(pid, request_id), to: SessionMockProvider

    @impl MingaAgent.Provider
    defdelegate new_session(pid), to: SessionMockProvider

    @impl MingaAgent.Provider
    defdelegate get_state(pid), to: SessionMockProvider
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

  defp dispatch_editor_event(state, msg) do
    {:noreply, next} = MingaEditor.handle_info(msg, state)
    next
  end

  defp await_editor_move_event(state) do
    assert_receive {:project_move_event, _event} = msg
    dispatch_editor_event(state, msg)
  end

  defp setup_two_scratch_conversations(dir, opts \\ []) do
    id_a = "session-routing-a-#{System.unique_integer([:positive])}"
    id_b = "session-routing-b-#{System.unique_integer([:positive])}"
    {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
    {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)

    on_exit(fn ->
      File.rm_rf(dir_a)
      File.rm_rf(dir_b)
    end)

    for {filename, content} <- Keyword.get(opts, :files_a, []) do
      File.write!(Path.join(dir_a, filename), content)
    end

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

    state =
      make_state(dir)
      |> attach_session(id_a, session_a)
      |> attach_session(id_b, session_b)
      |> ConversationWorkflow.open(id_a)
      |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :thinking}})
      |> dispatch_editor_event({:agent_event, session_b, {:display_status_changed, :thinking}})

    %{
      state: state,
      id_a: id_a,
      id_b: id_b,
      session_a: session_a,
      session_b: session_b,
      scratch_a: scratch_a,
      scratch_b: scratch_b,
      dir_a: dir_a,
      dir_b: dir_b
    }
  end

  defp await_move_ok(state, session_id) do
    assert_receive {:project_move_event,
                    {:prepared, _, ^session_id, _, :tool, {:ready, _, _}} = prepared}

    state = ProjectMove.receive_event(state, prepared)

    assert_receive {:project_move_event,
                    {:moved, _, ^session_id, _, :tool, {:ok, _, _, _}} = moved}

    ProjectMove.receive_event(state, moved)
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
        |> GuiActionHandler.dispatch({:surface_action_payload, 193, 1, "change", 0, 0, new_path})
        |> GuiActionHandler.dispatch({:surface_action, 193, 1, "submit", 0})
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

    test "ignores path edits and duplicate submits while creating a project", %{tmp_dir: dir} do
      state = make_state(dir)
      opened = ProjectCommands.execute(state, :project_new)
      first_path = Path.join(dir, "first-app")
      second_path = Path.join(dir, "second-app")

      submitting =
        opened
        |> MingaEditor.Commands.Launchpad.new_project_modal_change(first_path)
        |> MingaEditor.Commands.Launchpad.new_project_modal_submit()

      assert {:new_project, %{submitting?: true, path_text: ^first_path} = payload} =
               submitting.shell_runtime.state.modal

      assert MingaEditor.State.ModalOverlay.NewProject.update_path(payload, second_path) ==
               payload

      after_edit_and_resubmit =
        submitting
        |> MingaEditor.Commands.Launchpad.new_project_modal_change(second_path)
        |> MingaEditor.Commands.Launchpad.new_project_modal_submit()

      assert {:new_project, %{submitting?: true, path_text: ^first_path}} =
               after_edit_and_resubmit.shell_runtime.state.modal

      done = await_event(after_edit_and_resubmit)
      assert File.dir?(Path.join(first_path, ".git"))
      refute File.exists?(second_path)
      refute_receive {:project_move_event, _}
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

    test "returns New project modal to editable state when MoveCoordinator fails or times out waiting for its lock",
         %{tmp_dir: dir} do
      new_path = Path.join(dir, "coord-fail-modal-app")
      {:ok, canon_dir} = Minga.Project.Root.canonical_path(dir)
      lock_key = Path.join(canon_dir, "coord-fail-modal-app")
      {:ok, coord} = Minga.Project.MoveCoordinator.start_link(name: nil)
      test_pid = self()

      # 1. Lock timeout while another holder holds the lock returns the modal to editing.
      holder =
        Task.async(fn ->
          Minga.Project.MoveCoordinator.with_lock(
            lock_key,
            fn ->
              send(test_pid, {:modal_lock_held, self()})

              receive do
                :release_modal_lock -> :ok
              end
            end,
            coord
          )
        end)

      assert_receive {:modal_lock_held, holder_pid}

      opened = enter_submitting(make_state(dir), new_path)

      {:new_project, %NewProjectPayload{submitting?: true}} = opened.shell_runtime.state.modal

      submitting =
        ProjectMove.start_create_project(opened, new_path,
          move_coordinator: coord,
          lock_timeout: 50
        )

      failed = await_event(submitting)

      assert {:new_project,
              %NewProjectPayload{
                attempt: nil,
                submitting?: false,
                can_submit?: false,
                path_text: ^new_path,
                error: error
              }} = failed.shell_runtime.state.modal

      assert error =~ "Could not coordinate project"

      send(holder_pid, :release_modal_lock)
      assert :ok = Task.await(holder)

      # 2. Coordinator exit while waiting for its lock also surfaces the error and returns to editing.
      {:ok, dying_coord} = GenServer.start(Minga.Project.MoveCoordinator, :ok)

      holder_2 =
        Task.async(fn ->
          Minga.Project.MoveCoordinator.with_lock(
            lock_key,
            fn ->
              send(test_pid, {:dying_lock_held, self()})

              receive do
                :never -> :ok
              end
            end,
            dying_coord
          )
        end)

      assert_receive {:dying_lock_held, holder_2_pid}

      {:new_project, %NewProjectPayload{} = failed_payload} = failed.shell_runtime.state.modal

      reopened =
        ModalWorkflow.transition(
          failed,
          {:new_project, NewProjectPayload.submitting(failed_payload)}
        )

      :erlang.trace(dying_coord, true, [:receive])

      submitting_2 =
        try do
          state_2 =
            ProjectMove.start_create_project(reopened, new_path,
              move_coordinator: dying_coord,
              lock_timeout: 5_000
            )

          assert_receive {:trace, ^dying_coord, :receive,
                          {:"$gen_call", _, {:acquire_lock, ^lock_key, _, _}}}

          state_2
        after
          :erlang.trace(dying_coord, false, [:receive])
        end

      GenServer.stop(dying_coord, :normal)
      send(holder_2_pid, :never)
      assert :ok = Task.await(holder_2)

      failed_2 = await_event(submitting_2)

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^new_path,
                error: error_2
              }} = failed_2.shell_runtime.state.modal

      assert error_2 =~ "Could not coordinate project"
    end

    test "refuses New project creation and existing-directory adoption when MoveCoordinator is absent or adoption times out",
         %{tmp_dir: dir} do
      # 1. Absent coordinator before acquisition refuses {:create, path} without creating the dir.
      missing_path = Path.join(dir, "absent-coord-create")

      failed_create =
        make_state(dir)
        |> enter_submitting(missing_path)
        |> ProjectMove.start_create_project(missing_path,
          move_coordinator: :missing_move_coordinator_before_acquire
        )
        |> await_event()

      refute File.exists?(missing_path)

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^missing_path,
                error: create_error
              }} = failed_create.shell_runtime.state.modal

      assert create_error =~ "Could not coordinate project"

      # 2. Existing directory refuses adoption when coordinator is absent or adoption lock times out.
      existing_path = Path.join(dir, "existing-coord-fail")
      File.mkdir_p!(Path.join(existing_path, ".git"))
      {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing_path)

      failed_existing_absent =
        make_state(dir)
        |> enter_submitting(existing_path)
        |> ProjectMove.start_create_project(existing_path,
          move_coordinator: :missing_move_coordinator_before_adopt
        )
        |> await_event()

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^existing_path,
                error: absent_error
              }} = failed_existing_absent.shell_runtime.state.modal

      assert absent_error =~ "Could not coordinate project"

      # Lock timeout while another caller holds canonical destination lock.
      {:ok, coord} = Minga.Project.MoveCoordinator.start_link(name: nil)
      test_pid = self()

      holder =
        Task.async(fn ->
          Minga.Project.MoveCoordinator.with_lock(
            canon_existing,
            fn ->
              send(test_pid, {:existing_lock_held, self()})

              receive do
                :release_existing_lock -> :ok
              end
            end,
            coord
          )
        end)

      assert_receive {:existing_lock_held, holder_pid}

      failed_existing_timeout =
        make_state(dir)
        |> enter_submitting(existing_path)
        |> ProjectMove.start_create_project(existing_path,
          move_coordinator: coord,
          lock_timeout: 50
        )
        |> await_event()

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^existing_path,
                error: timeout_error
              }} = failed_existing_timeout.shell_runtime.state.modal

      assert timeout_error =~ "Could not coordinate project"

      send(holder_pid, :release_existing_lock)
      assert :ok = Task.await(holder)
    end

    test "returns missing-directory error in New project dialog when a concurrent rollback deletes the target before adoption acquires its lock",
         %{tmp_dir: dir} do
      existing_path = Path.join(dir, "rollback-deleted-before-adopt")
      File.mkdir_p!(Path.join(existing_path, ".git"))
      {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing_path)

      {:ok, coord} = Minga.Project.MoveCoordinator.start_link(name: nil)
      test_pid = self()

      # Concurrent move holds the destination lock to run rollback.
      rollback_holder =
        Task.async(fn ->
          Minga.Project.MoveCoordinator.with_lock(
            canon_existing,
            fn ->
              send(test_pid, {:rollback_lock_held, self()})

              receive do
                :finish_rollback ->
                  File.rm_rf!(canon_existing)
                  :ok
              end
            end,
            coord
          )
        end)

      assert_receive {:rollback_lock_held, holder_pid}

      # New Project classifies existing_path as {:existing, canon_existing} and queues for adoption lock.
      base_state = make_state(dir)
      :erlang.trace(coord, true, [:receive])

      submitting =
        try do
          state =
            base_state
            |> enter_submitting(existing_path)
            |> ProjectMove.start_create_project(existing_path,
              move_coordinator: coord,
              lock_timeout: 5_000
            )

          assert_receive {:trace, ^coord, :receive,
                          {:"$gen_call", _, {:acquire_lock, ^canon_existing, _, _}}}

          state
        after
          :erlang.trace(coord, false, [:receive])
        end

      # Rollback deletes the directory under its lock before releasing to adoption.
      send(holder_pid, :finish_rollback)
      assert :ok = Task.await(rollback_holder)

      failed = await_event(submitting)

      assert {:new_project,
              %NewProjectPayload{
                submitting?: false,
                can_submit?: false,
                path_text: ^existing_path,
                error: error
              }} = failed.shell_runtime.state.modal

      assert error =~ "no longer exists"
      refute canon_existing in Project.known_projects(base_state.interaction.project_server)
      refute File.exists?(canon_existing)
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
        |> await_move_ok(id_a)

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert Session.working_folder(session_b) == scratch_b
      assert ProjectMove.pending_tool_moves(after_a) == %{id_b => target_b}

      # Stale-busy race on a tool request re-queues for that exact session_id.
      busy_id_b_session =
        start_supervised!(
          {Session,
           session_id: "busy-race-" <> id_b,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [working_folder: scratch_b, project_root: dir_b]},
          id: {:stale_busy_race_b, System.unique_integer([:positive])}
        )

      assert :ok = Session.send_prompt(busy_id_b_session, "busy work")

      preparing_b =
        after_a
        |> Conversations.update(id_b, &Conversation.attach(&1, busy_id_b_session))
        |> Conversations.update(id_b, &Conversation.set_status(&1, :idle))
        |> ProjectMove.handle_tool_request(id_b, target_b, true)
        |> Conversations.update(id_b, &Conversation.set_status(&1, :thinking))

      assert_receive {:project_move_event,
                      {:prepared, _, ^id_b, ^target_b, :tool, {:error, :session_busy}} =
                        stale_busy_event}

      requeued = ProjectMove.receive_event(preparing_b, stale_busy_event)

      assert ProjectMove.pending_tool_moves(requeued) == %{id_b => target_b}

      # Session B ends in :error and still drains its own pending move cleanly.
      after_b =
        requeued
        |> Conversations.update(id_b, &Conversation.attach(&1, session_b))
        |> Conversations.update(id_b, &Conversation.set_status(&1, :error))
        |> ProjectMove.run_pending_if_idle(session_b, :error)
        |> await_move_ok(id_b)

      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)
      assert Session.working_folder(session_b) == {:project, canon_b}
      assert ProjectMove.pending_tool_moves(after_b) == %{}
    end

    test "retries a queued tool-requested move immediately when an idle transition arrived while prepare was running",
         %{tmp_dir: dir} do
      session_id = "session-idle-race-#{System.unique_integer([:positive])}"

      scratch_dir = Path.join(dir, "idle-race-scratch")
      File.mkdir_p!(scratch_dir)
      {:ok, canon_scratch} = Minga.Project.Root.canonical_path(scratch_dir)
      scratch = {:scratch, canon_scratch}
      target = Path.join(dir, "idle-race-target")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: canon_scratch]
        )

      _state =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.handle_tool_request(session_id, target, true)
        |> await_event()
        |> await_event()

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert Session.working_folder(session) == {:project, canon_target}

      # Now reset into a fresh source and simulate the real busy-prep vs idle-event race:
      # 1. Start a busy turn via SessionSlowMockProvider, queue a move, and trigger start_prepare while busy.
      # 2. Complete turn and deliver idle BEFORE {:prepared, {:error, :session_busy}}.
      # 3. Process {:prepared, {:error, :session_busy}} -> retries immediately instead of stalling.
      second_id = "session-idle-race-2-#{System.unique_integer([:positive])}"
      second_target = Path.join(dir, "idle-race-second-target")
      source_2 = Path.join(dir, "idle-race-source-2")
      File.mkdir_p!(Path.join(source_2, ".git"))
      {:ok, canon_source_2} = Minga.Project.Root.canonical_path(source_2)

      busy_session =
        start_supervised!(
          {Session,
           session_id: second_id,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: {:project, canon_source_2},
             project_root: canon_source_2
           ]},
          id: {:idle_race_busy, System.unique_integer([:positive])}
        )

      :ok = Session.subscribe(busy_session)
      assert :ok = Session.send_prompt(busy_session, "busy work")
      busy_provider = MingaAgent.Session.ProviderLifecycle.pid(Call.state(busy_session).provider)
      _ = Call.state(busy_provider)

      state_during_prep =
        make_state(dir)
        |> attach_session(second_id, busy_session)
        |> Conversations.update(second_id, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(second_id, second_target, true)
        |> ProjectMove.run_pending_if_idle(busy_session, :idle)

      # Wait for the in-flight prepare task to finish with {:error, :session_busy}, before feeding it to receive_event.
      assert_receive {:project_move_event,
                      {:prepared, _, ^second_id, ^second_target, :tool, {:error, :session_busy}} =
                        busy_prepared_event}

      # Finish the turn so busy_session is now idle, and deliver the idle transition BEFORE busy_prepared_event.
      Minga.Test.SessionSlowMockProvider.proceed(busy_provider)
      assert_receive {:agent_event, ^busy_session, {:status_changed, :idle}}

      state_after_idle =
        state_during_prep
        |> Conversations.update(second_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(busy_session, :idle)

      assert ProjectMove.pending_tool_moves(state_after_idle) == %{}

      # Now deliver the stale busy_prepared_event -> retries immediately instead of stalling.
      final_state =
        state_after_idle
        |> ProjectMove.receive_event(busy_prepared_event)
        |> await_move_ok(second_id)

      {:ok, canon_second} = Minga.Project.Root.canonical_path(second_target)
      assert Session.working_folder(busy_session) == {:project, canon_second}
      assert ProjectMove.pending_tool_moves(final_state) == %{}
    end

    test "retries a queued tool-requested move immediately when an idle transition arrived while execution returned :session_busy",
         %{tmp_dir: dir} do
      session_id = "session-exec-idle-race-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "exec-idle-source")
      target = Path.join(dir, "exec-idle-target")
      File.mkdir_p!(Path.join(source, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: {:project, canon_source},
             project_root: canon_source
           ]},
          id: {:exec_idle_race, System.unique_integer([:positive])}
        )

      state_ready =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.handle_tool_request(session_id, target, true)

      assert_receive {:project_move_event,
                      {:prepared, _, ^session_id, ^target, :tool, {:ready, _, _}} = ready_event}

      # A turn starts on session right as execution begins, so execute_move_io returns :session_busy.
      :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "busy work")
      provider_pid = MingaAgent.Session.ProviderLifecycle.pid(Call.state(session).provider)
      _ = Call.state(provider_pid)

      state_executing = ProjectMove.receive_event(state_ready, ready_event)

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, _, :tool, {:error, :session_busy}} =
                        busy_moved_event}

      # Turn completes and idle transition arrives on editor BEFORE busy_moved_event is processed.
      Minga.Test.SessionSlowMockProvider.proceed(provider_pid)
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      state_after_idle =
        state_executing
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)

      assert ProjectMove.pending_tool_moves(state_after_idle) == %{}

      # Deliver the late busy_moved_event -> retries immediately with carried attempt & idle_gen.
      final_state =
        state_after_idle
        |> ProjectMove.receive_event(busy_moved_event)
        |> await_move_ok(session_id)

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert Session.working_folder(session) == {:project, canon_target}
      assert ProjectMove.pending_tool_moves(final_state) == %{}
    end

    test "drains a queued superseding move when the older executing move returns :session_busy after the chat already went idle",
         %{tmp_dir: dir} do
      for origin_a <- [:tool, :prompt] do
        session_id = "session-superseded-busy-#{origin_a}-#{System.unique_integer([:positive])}"
        source = Path.join(dir, "superseded-busy-source-#{origin_a}")
        target_a = Path.join(dir, "superseded-busy-a-#{origin_a}")
        target_b = Path.join(dir, "superseded-busy-b-#{origin_a}")
        File.mkdir_p!(Path.join(source, ".git"))
        File.mkdir_p!(Path.join(target_a, ".git"))
        File.mkdir_p!(Path.join(target_b, ".git"))
        {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
        {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

        session =
          start_supervised!(
            {Session,
             session_id: session_id,
             provider: Minga.Test.SessionSlowMockProvider,
             persist?: false,
             model_name: "anthropic/claude-sonnet-4",
             credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
             provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]},
            id: {:superseded_busy_session, origin_a, System.unique_integer([:positive])}
          )

        state_0 =
          make_state(dir)
          |> attach_session(session_id, session)
          |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

        state_ready =
          case origin_a do
            :tool -> ProjectMove.handle_tool_request(state_0, session_id, canon_a, false)
            :prompt -> ProjectMove.submit_target(state_0, canon_a)
          end

        assert_receive {:project_move_event,
                        {:prepared, _, ^session_id, ^canon_a, ^origin_a, {:ready, _, _}} =
                          ready_event}

        # Start an active turn right before execution begins so Move A hits :session_busy inside Session.
        :ok = Session.subscribe(session)
        assert :ok = Session.send_prompt(session, "work")
        provider_pid = MingaAgent.Session.ProviderLifecycle.pid(Call.state(session).provider)
        _ = Call.state(provider_pid)

        state_executing = ProjectMove.receive_event(state_ready, ready_event)

        busy_state =
          Conversations.update(
            state_executing,
            session_id,
            &Conversation.set_status(&1, :thinking)
          )

        assert_receive {:project_move_event,
                        {:moved, _attempt_a, ^session_id, ^canon_a, ^origin_a,
                         {:error, :session_busy}} = busy_moved_event}

        # While Move A's in-flight slot is still occupied, queue Move B and let the chat go idle.
        queued_b = ProjectMove.handle_tool_request(busy_state, session_id, canon_b, false)
        assert ProjectMove.pending_tool_moves(queued_b) == %{session_id => canon_b}

        Minga.Test.SessionSlowMockProvider.proceed(provider_pid)
        assert_receive {:agent_event, ^session, {:status_changed, :idle}}

        still_queued =
          queued_b
          |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
          |> ProjectMove.run_pending_if_idle(session, :idle)

        assert ProjectMove.pending_tool_moves(still_queued) == %{session_id => canon_b}

        # Delivering Move A's superseded :session_busy frees the slot and drains Move B immediately.
        final_state =
          still_queued
          |> ProjectMove.receive_event(busy_moved_event)
          |> await_move_ok(session_id)

        assert Session.working_folder(session) == {:project, canon_b}
        assert final_state.workspace.file_tree.project_root == canon_b
        assert ProjectMove.pending_tool_moves(final_state) == %{}
      end
    end

    test "queues a concurrent tool move started while prompt move is executing when a turn starts before preparation returns",
         %{tmp_dir: dir} do
      session_id = "session-prompt-concurrent-busy-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "concurrent-busy-source")
      proj_a = Path.join(dir, "concurrent-busy-a")
      proj_b = Path.join(dir, "concurrent-busy-b")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      parent = self()

      session =
        spawn(fn -> deferred_cwf_session_loop(parent, {:project, canon_source}, 0, nil) end)

      on_exit(fn -> send(session, :stop) end)

      state_0 =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

      # Start :prompt Move A and hold its :change_working_folder reply while keeping snapshot/active? responsive.
      send(session, :hold_next_cwf)

      state_executing_a =
        state_0
        |> ProjectMove.submit_target(canon_a)
        |> await_event()

      assert_receive {:cwf_held, {:project, ^canon_a}}

      # While idle, tool Move B starts preparing concurrently with started_while_in_flight?: true.
      state_preparing_b =
        ProjectMove.handle_tool_request(state_executing_a, session_id, canon_b, false)

      assert_receive {:project_move_event,
                      {:prepared, attempt_b, ^session_id, ^canon_b, :tool, {:ready, _, _}} =
                        ready_b}

      assert attempt_b.started_while_in_flight? == true

      # A turn starts before ready_b is delivered -> Move B queues instead of being dropped.
      busy_before_ready =
        Conversations.update(
          state_preparing_b,
          session_id,
          &Conversation.set_status(&1, :thinking)
        )

      after_ready_b = ProjectMove.receive_event(busy_before_ready, ready_b)

      assert ProjectMove.pending_tool_moves(after_ready_b) == %{session_id => canon_b}

      # Release Move A so it completes in canon_a while the chat is still busy.
      send(session, :release_held_cwf)

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_a, :prompt, {:ok, ^canon_a, false, false}} =
                        moved_a}

      after_move_a = ProjectMove.receive_event(after_ready_b, moved_a)

      assert GenServer.call(session, :working_folder) == {:project, canon_a}
      assert ProjectMove.pending_tool_moves(after_move_a) == %{session_id => canon_b}

      # Once the turn finishes and goes idle, queued Move B drains and completes in canon_b.
      final_state =
        after_move_a
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)
        |> await_move_ok(session_id)

      assert GenServer.call(session, :working_folder) == {:project, canon_b}
      assert final_state.workspace.file_tree.project_root == canon_b
      assert ProjectMove.pending_tool_moves(final_state) == %{}
    end

    test "queues concurrent tool move hitting scratch confirmation while prompt Scratch move is executing, then shows an answerable confirmation once the first settles",
         %{tmp_dir: dir} do
      for action <- [:confirm_yes, :cancel] do
        session_id =
          "session-concurrent-scratch-confirm-#{action}-#{System.unique_integer([:positive])}"

        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        File.mkdir_p!(scratch_dir)
        scratch_file = Path.join(scratch_dir, "notes.ex")
        File.write!(scratch_file, "from scratch\n")

        proj_a = Path.join(dir, "concurrent-confirm-a-#{action}")
        proj_b = Path.join(dir, "concurrent-confirm-b-#{action}")
        File.mkdir_p!(Path.join(proj_a, ".git"))
        File.mkdir_p!(Path.join(proj_b, ".git"))
        {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

        parent = self()
        session = spawn(fn -> deferred_cwf_session_loop(parent, scratch, 0, nil) end)
        on_exit(fn -> send(session, :stop) end)

        state_0 =
          make_state(dir)
          |> attach_session(session_id, session)
          |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

        # Submit Move 1 (:prompt Scratch move) and hold it executing before commit.
        prompted_1 =
          state_0
          |> ProjectMove.submit_target(canon_a)
          |> await_event()

        assert {:prompt,
                %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_1}}}} =
                 prompted_1.shell_runtime.state.modal

        send(session, :hold_next_cwf)

        executing_1 =
          MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), %{
            pending: pending_1
          })

        assert_receive {:cwf_held, {:project, ^canon_a}}

        # Submit approved tool Move 2 while Move 1 is still executing in scratch:
        # Move 2 hits {:prompt_scratch_confirm, ...} while idle, must queue rather than
        # presenting an unanswerable modal under Move 1's request_id.
        after_prepared_2 =
          executing_1
          |> ProjectMove.handle_tool_request(session_id, canon_b, false)
          |> await_event()

        assert after_prepared_2.shell_runtime.state.modal == :none
        assert ProjectMove.pending_tool_moves(after_prepared_2) == %{session_id => canon_b}

        # Move 1 fails/settles without committing (staying in scratch) -> Move 2 drains,
        # registers its own request_id in project_move_requests, and shows its own confirmation.
        send(session, {:fail_held_cwf, {:error, :session_busy}})

        prompted_2 =
          after_prepared_2
          |> await_event()
          |> await_event()

        assert {:prompt,
                %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_2}}}} =
                 prompted_2.shell_runtime.state.modal

        assert is_reference(pending_2.request_id)
        expected_req_id = pending_2.request_id

        assert {^expected_req_id, _epoch} =
                 prompted_2.agent_connection.project_move_requests[session_id]

        assert EditorState.current_project_move?(prompted_2, session_id, pending_2.request_id)
        assert ProjectMove.pending_tool_moves(prompted_2) == %{}

        case action do
          :confirm_yes ->
            final_state =
              MoveToProjectConfirm.on_submit(
                "y",
                ModalWorkflow.close(prompted_2),
                %{pending: pending_2}
              )
              |> await_event()

            assert GenServer.call(session, :working_folder) == {:project, canon_b}
            assert final_state.workspace.file_tree.project_root == canon_b
            assert File.read!(Path.join(canon_b, "notes.ex")) == "from scratch\n"
            refute File.exists?(scratch_dir)

          :cancel ->
            cancelled =
              MoveToProjectConfirm.on_cancel(ModalWorkflow.close(prompted_2), %{
                pending: pending_2
              })

            assert cancelled.shell_runtime.state.modal == :none
            assert cancelled.shell_runtime.state.notice.message == "Move to project cancelled."
            assert cancelled.agent_connection.project_move_requests == %{}
            assert GenServer.call(session, :working_folder) == scratch
            assert File.read!(scratch_file) == "from scratch\n"
            refute File.exists?(Path.join(canon_b, "notes.ex"))
        end
      end
    end

    test "supersedes earlier concurrent tool preparation when a newer tool approval arrives while prompt move is held, in both reply orders",
         %{tmp_dir: dir} do
      for order <- [:b_then_c, :c_then_b] do
        session_id =
          "session-concurrent-order-#{order}-#{System.unique_integer([:positive])}"

        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        File.mkdir_p!(scratch_dir)
        scratch_file = Path.join(scratch_dir, "notes.ex")
        File.write!(scratch_file, "from scratch #{order}\n")

        proj_a = Path.join(dir, "concurrent-order-a-#{order}")
        proj_b = Path.join(dir, "concurrent-order-b-#{order}")
        proj_c = Path.join(dir, "concurrent-order-c-#{order}")
        File.mkdir_p!(Path.join(proj_a, ".git"))
        File.mkdir_p!(Path.join(proj_b, ".git"))
        File.mkdir_p!(Path.join(proj_c, ".git"))
        {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
        {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)

        parent = self()
        session = spawn(fn -> deferred_cwf_session_loop(parent, scratch, 0, nil) end)
        on_exit(fn -> send(session, :stop) end)

        state_0 =
          make_state(dir)
          |> attach_session(session_id, session)
          |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

        prompted_1 =
          state_0
          |> ProjectMove.submit_target(canon_a)
          |> await_event()

        assert {:prompt,
                %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_1}}}} =
                 prompted_1.shell_runtime.state.modal

        send(session, :hold_next_cwf)

        executing_1 =
          MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), %{
            pending: pending_1
          })

        assert_receive {:cwf_held, {:project, ^canon_a}}

        # Hold :working_folder reads so tool approvals B and C both start preparing before either replies.
        send(session, :hold_fences)

        after_req_b = ProjectMove.handle_tool_request(executing_1, session_id, canon_b, false)
        assert_receive {:fence_held, from_b}

        after_req_c = ProjectMove.handle_tool_request(after_req_b, session_id, canon_c, false)
        assert_receive {:fence_held, from_c}

        send(session, :release_fences)

        after_both_replies =
          case order do
            :b_then_c ->
              send(session, {:reply_fence, from_b})
              after_b = await_event(after_req_c)
              # Stale B reply must be dropped and never claim the queue or show a modal.
              assert after_b.shell_runtime.state.modal == :none
              assert ProjectMove.pending_tool_moves(after_b) == %{}

              send(session, {:reply_fence, from_c})
              after_c = await_event(after_b)
              assert after_c.shell_runtime.state.modal == :none
              assert ProjectMove.pending_tool_moves(after_c) == %{session_id => canon_c}
              after_c

            :c_then_b ->
              send(session, {:reply_fence, from_c})
              after_c = await_event(after_req_c)
              assert after_c.shell_runtime.state.modal == :none
              assert ProjectMove.pending_tool_moves(after_c) == %{session_id => canon_c}

              send(session, {:reply_fence, from_b})
              after_b = await_event(after_c)
              # Stale B reply arriving second must never displace C.
              assert after_b.shell_runtime.state.modal == :none
              assert ProjectMove.pending_tool_moves(after_b) == %{session_id => canon_c}
              after_b
          end

        # Move 1 settles without committing -> queued Move C drains and opens confirmation for C.
        send(session, {:fail_held_cwf, {:error, :session_busy}})

        prompted_c =
          after_both_replies
          |> await_event()
          |> await_event()

        assert {:prompt,
                %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_c}}}} =
                 prompted_c.shell_runtime.state.modal

        assert {:existing, ^canon_c} = pending_c.target
        assert EditorState.current_project_move?(prompted_c, session_id, pending_c.request_id)
        assert ProjectMove.pending_tool_moves(prompted_c) == %{}

        final_state =
          MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_c), %{
            pending: pending_c
          })
          |> await_event()

        assert GenServer.call(session, :working_folder) == {:project, canon_c}
        assert final_state.workspace.file_tree.project_root == canon_c
        assert File.read!(Path.join(canon_c, "notes.ex")) == "from scratch #{order}\n"
        refute File.exists?(Path.join(canon_b, "notes.ex"))
        refute File.exists?(scratch_dir)
      end
    end

    test "preserves newer concurrent tool preparation across older manual move completion so restart recovery requeues it on the replacement session",
         %{tmp_dir: dir} do
      session_id = "session-finish-preserves-prepare-#{System.unique_integer([:positive])}"

      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.mkdir_p!(scratch_dir)
      scratch_file = Path.join(scratch_dir, "notes.ex")
      File.write!(scratch_file, "from scratch\n")

      proj_a = Path.join(dir, "finish-preserves-a")
      proj_b = Path.join(dir, "finish-preserves-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      parent = self()
      old_session = spawn(fn -> deferred_cwf_session_loop(parent, scratch, 0, nil) end)
      on_exit(fn -> send(old_session, :stop) end)

      state_0 =
        make_state(dir)
        |> attach_session(session_id, old_session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

      # Manual Move A (:prompt) opens confirmation and starts executing in scratch -> proj_a.
      prompted_a =
        state_0
        |> ProjectMove.submit_target(canon_a)
        |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_a}}}} =
               prompted_a.shell_runtime.state.modal

      send(old_session, :hold_next_cwf)

      executing_a =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), %{pending: pending_a})

      assert_receive {:cwf_held, {:project, ^canon_a}}

      # Hold :working_folder so approved tool Move B stays in preparing_project_moves.
      send(old_session, :hold_fences)
      after_req_b = ProjectMove.handle_tool_request(executing_a, session_id, canon_b, false)
      assert_receive {:fence_held, from_b}

      assert {ref_b, ^old_session, ^canon_b, :tool} =
               after_req_b.agent_connection.preparing_project_moves[session_id]

      assert after_req_b.agent_connection.concurrent_tool_prepare_refs[session_id] == ref_b

      # Manual Move A finishes and commits canon_a before Move B's preparation reply arrives.
      send(old_session, :release_held_cwf)
      after_a_done = await_event(after_req_b)

      assert after_a_done.agent_connection.project_move_requests == %{}
      assert after_a_done.agent_connection.in_flight_project_moves == %{}
      assert after_a_done.workspace.file_tree.project_root == canon_a
      assert File.read!(Path.join(canon_a, "notes.ex")) == "from scratch\n"
      refute File.exists?(scratch_dir)

      # Move B's preparation record and concurrent ref must remain intact for restart recovery.
      assert {^ref_b, ^old_session, ^canon_b, :tool} =
               after_a_done.agent_connection.preparing_project_moves[session_id]

      assert after_a_done.agent_connection.concurrent_tool_prepare_refs[session_id] == ref_b

      # Replace the Session before Move B's preparation reply arrives.
      new_session =
        spawn(fn -> deferred_cwf_session_loop(parent, {:project, canon_a}, 1, nil) end)

      on_exit(fn -> send(new_session, :stop) end)

      restarted =
        after_a_done
        |> Conversations.update(
          session_id,
          &Conversation.refresh_session_pid(&1, old_session, new_session)
        )
        |> ProjectMove.session_restarted(session_id, old_session, new_session)

      assert ProjectMove.pending_tool_moves(restarted) == %{session_id => canon_b}
      assert restarted.agent_connection.preparing_project_moves == %{}
      assert restarted.agent_connection.concurrent_tool_prepare_refs == %{}

      # Old session's late preparation reply is ignored cleanly; replacement reconciliation drains Move B.
      send(old_session, :release_fences)
      send(old_session, {:reply_fence, from_b})

      final_state =
        restarted
        |> await_event()
        |> await_event()
        |> await_event()
        |> await_event()

      assert GenServer.call(new_session, :working_folder) == {:project, canon_b}
      assert final_state.workspace.file_tree.project_root == canon_b
      assert ProjectMove.pending_tool_moves(final_state) == %{}
    end

    test "supersedes an already queued move when a newer concurrent tool preparation is pending, across both ordinary settlement and session restart",
         %{tmp_dir: dir} do
      for mode <- [:ordinary_settle, :restart] do
        session_id = "session-queued-then-c-#{mode}-#{System.unique_integer([:positive])}"

        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        File.mkdir_p!(scratch_dir)
        File.write!(Path.join(scratch_dir, "notes.ex"), "from scratch #{mode}\n")

        proj_a = Path.join(dir, "queued-then-c-a-#{mode}")
        proj_b = Path.join(dir, "queued-then-c-b-#{mode}")
        proj_c = Path.join(dir, "queued-then-c-c-#{mode}")
        File.mkdir_p!(Path.join(proj_a, ".git"))
        File.mkdir_p!(Path.join(proj_b, ".git"))
        File.mkdir_p!(Path.join(proj_c, ".git"))
        {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
        {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)

        parent = self()
        old_session = spawn(fn -> deferred_cwf_session_loop(parent, scratch, 0, nil) end)
        on_exit(fn -> send(old_session, :stop) end)

        state_0 =
          make_state(dir)
          |> attach_session(session_id, old_session)
          |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))

        # Move A (:prompt) opens confirmation and starts executing in scratch -> proj_a.
        prompted_a =
          state_0
          |> ProjectMove.submit_target(canon_a)
          |> await_event()

        assert {:prompt,
                %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_a}}}} =
                 prompted_a.shell_runtime.state.modal

        send(old_session, :hold_next_cwf)

        executing_a =
          MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), %{
            pending: pending_a
          })

        assert_receive {:cwf_held, {:project, ^canon_a}}

        # Tool Move B prepares and queues in pending_project_moves while Move A is executing.
        after_b_queued =
          executing_a
          |> ProjectMove.handle_tool_request(session_id, canon_b, false)
          |> await_event()

        assert ProjectMove.pending_tool_moves(after_b_queued) == %{session_id => canon_b}

        # Tool Move C arrives while Move A is still executing and holds in preparing_project_moves.
        send(old_session, :hold_fences)

        after_c_started =
          ProjectMove.handle_tool_request(after_b_queued, session_id, canon_c, false)

        assert_receive {:fence_held, from_c}

        # Starting C concurrently must immediately clear superseded B from the queue.
        assert ProjectMove.pending_tool_moves(after_c_started) == %{}

        assert {ref_c, ^old_session, ^canon_c, :tool} =
                 after_c_started.agent_connection.preparing_project_moves[session_id]

        assert after_c_started.agent_connection.concurrent_tool_prepare_refs[session_id] == ref_c

        case mode do
          :ordinary_settle ->
            # Move A settles ordinarily before C's preparation reply arrives; B must not drain.
            send(old_session, :release_held_cwf)
            after_a_settled = await_event(after_c_started)

            assert ProjectMove.pending_tool_moves(after_a_settled) == %{}

            assert {^ref_c, ^old_session, ^canon_c, :tool} =
                     after_a_settled.agent_connection.preparing_project_moves[session_id]

            assert after_a_settled.agent_connection.concurrent_tool_prepare_refs[session_id] ==
                     ref_c

            # Release C's held preparation -> C re-prepares from canon_a and commits canon_c.
            send(old_session, :release_fences)
            send(old_session, {:reply_fence, from_c})

            final_state =
              after_a_settled
              |> await_event()
              |> await_event()
              |> await_event()

            assert GenServer.call(old_session, :working_folder) == {:project, canon_c}
            assert ProjectMove.pending_tool_moves(final_state) == %{}
            assert File.read!(Path.join(canon_a, "notes.ex")) == "from scratch #{mode}\n"
            refute File.exists?(Path.join(canon_b, "notes.ex"))

          :restart ->
            # Session is replaced while Move A is in flight and Move C is preparing (superseding B).
            new_session =
              spawn(fn -> deferred_cwf_session_loop(parent, scratch, 0, nil) end)

            on_exit(fn -> send(new_session, :stop) end)

            restarted =
              after_c_started
              |> Conversations.update(
                session_id,
                &Conversation.refresh_session_pid(&1, old_session, new_session)
              )
              |> ProjectMove.session_restarted(session_id, old_session, new_session)

            # Restart recovery must retain C (not B) in pending_project_moves.
            assert ProjectMove.pending_tool_moves(restarted) == %{session_id => canon_c}
            assert restarted.agent_connection.preparing_project_moves == %{}
            assert restarted.agent_connection.concurrent_tool_prepare_refs == %{}

            send(old_session, :release_fences)
            send(old_session, {:reply_fence, from_c})

            # Move A fails on the dead session, old C prepare is ignored, and reconcile drains C onto new_session.
            send(old_session, {:fail_held_cwf, {:error, :session_busy}})

            after_reconciled_c =
              restarted
              |> await_event()
              |> await_event()
              |> await_event()
              |> await_event()

            assert {:prompt,
                    %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_c}}}} =
                     after_reconciled_c.shell_runtime.state.modal

            assert {:existing, ^canon_c} = pending_c.target

            final_state =
              MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(after_reconciled_c), %{
                pending: pending_c
              })
              |> await_event()

            assert GenServer.call(new_session, :working_folder) == {:project, canon_c}
            assert final_state.workspace.file_tree.project_root == canon_c
            assert File.read!(Path.join(canon_c, "notes.ex")) == "from scratch #{mode}\n"
            refute File.exists?(Path.join(canon_b, "notes.ex"))
        end
      end
    end

    defp deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence? \\ false) do
      receive do
        :hold_next_cwf ->
          deferred_cwf_session_loop(owner, folder, seq, :arm, hold_fence?)

        :hold_fences ->
          deferred_cwf_session_loop(owner, folder, seq, hold, true)

        :release_fences ->
          deferred_cwf_session_loop(owner, folder, seq, hold, false)

        {:reply_fence, from} ->
          GenServer.reply(from, folder)
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        :release_held_cwf ->
          case hold do
            {from, new_folder, receipt?} ->
              next_seq = seq + 1
              reply = if receipt?, do: {:ok, {:committed, next_seq}}, else: :ok
              GenServer.reply(from, reply)
              deferred_cwf_session_loop(owner, new_folder, next_seq, nil, hold_fence?)

            _other ->
              deferred_cwf_session_loop(owner, folder, seq, nil, hold_fence?)
          end

        {:fail_held_cwf, error_reply} ->
          case hold do
            {from, _new_folder, _receipt?} ->
              GenServer.reply(from, error_reply)
              deferred_cwf_session_loop(owner, folder, seq, nil, hold_fence?)

            _other ->
              deferred_cwf_session_loop(owner, folder, seq, nil, hold_fence?)
          end

        {:"$gen_call", from, :active?} ->
          GenServer.reply(from, false)
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, :display_status} ->
          GenServer.reply(from, :idle)
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, :editor_snapshot} ->
          GenServer.reply(from, %{display_status: :idle})
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, :move_eligibility_fence} ->
          GenServer.reply(from, {:ok, {folder, seq}})
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, :working_folder} ->
          if hold_fence? do
            send(owner, {:fence_held, from})
          else
            GenServer.reply(from, folder)
          end

          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, {:working_folder_snapshot, _token}} ->
          GenServer.reply(from, {folder, seq, :not_committed})
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, :working_folder_snapshot} ->
          GenServer.reply(from, {folder, seq})
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, {:refresh_working_folder_prefix, _expected_folder}} ->
          GenServer.reply(from, :ok)
          deferred_cwf_session_loop(owner, folder, seq, hold, hold_fence?)

        {:"$gen_call", from, cwf_msg}
        when is_tuple(cwf_msg) and elem(cwf_msg, 0) == :change_working_folder ->
          {new_folder, before_commit, receipt?} = normalize_blocking_cwf(cwf_msg)

          if hold == :arm do
            send(owner, {:cwf_held, new_folder})

            deferred_cwf_session_loop(
              owner,
              folder,
              seq,
              {from, new_folder, receipt?},
              hold_fence?
            )
          else
            run_before_commit(before_commit)
            next_seq = seq + 1
            reply = if receipt?, do: {:ok, {:committed, next_seq}}, else: :ok
            GenServer.reply(from, reply)
            deferred_cwf_session_loop(owner, new_folder, next_seq, hold, hold_fence?)
          end

        :stop ->
          :ok
      end
    end

    test "resumes a queued approved tool move when manual compaction settles without a turn status change",
         %{tmp_dir: dir} do
      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, 150} = Minga.Config.Options.set(options, :agent_compaction_keep_recent_tokens, 150)

      session_id = "session-compact-move-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "compact-move-source")
      target = Path.join(dir, "compact-move-target")
      File.mkdir_p!(Path.join(source, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      padding = String.duplicate("context ", 45)

      session =
        Minga.Test.SessionCase.start_test_session(
          session_id: session_id,
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [
            test_pid: self(),
            summary: :hold,
            working_folder: {:project, canon_source},
            project_root: canon_source
          ],
          persist?: true,
          session_store_dir: Path.join(dir, "compact-store"),
          options_server: options
        )

      :ok = Session.subscribe(session)

      for n <- 1..3 do
        assert :ok = Session.send_prompt(session, "task #{n} #{padding}")
        assert_receive {:continuation_request, request}
        Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentStart{})

        outcome =
          MingaAgent.Session.Outcome.new(
            request,
            List.insert_at(request.messages, -1, ReqLLM.Context.assistant("done #{n} #{padding}"))
          )

        Minga.Test.SessionCase.send_provider_event(
          session,
          %MingaAgent.Event.AgentEnd{outcome: outcome}
        )

        assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      end

      assert :ok = Session.compact(session, await: false)
      assert_receive {:summary_held, worker}

      # Conversation status is already :idle during manual compaction, so prepare passes and
      # execute hits :session_busy and queues the approved tool move.
      state_during_compaction =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.handle_tool_request(session_id, target, true)
        |> await_event()
        |> await_event()

      assert ProjectMove.pending_tool_moves(state_during_compaction) == %{session_id => target}
      assert Session.working_folder(session) == {:project, canon_source}

      # Finish manual compaction: no turn status change is emitted, but :compaction_settled drains it.
      send(worker, {:release_summary, "held summary"})
      assert_receive {:agent_event, ^session, :compaction_settled}
      refute_received {:agent_event, ^session, {:status_changed, :idle}}

      final_state =
        state_during_compaction
        |> MingaEditor.Agent.Events.dispatch(session, :compaction_settled)
        |> await_event()
        |> await_event()

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert Session.working_folder(session) == {:project, canon_target}
      assert ProjectMove.pending_tool_moves(final_state) == %{}

      # Also verify background EventDispatcher routes :compaction_settled to drain pending moves.
      for n <- 4..6 do
        assert :ok = Session.send_prompt(session, "task #{n} #{padding}")
        assert_receive {:continuation_request, request}
        Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentStart{})

        outcome =
          MingaAgent.Session.Outcome.new(
            request,
            List.insert_at(request.messages, -1, ReqLLM.Context.assistant("done #{n} #{padding}"))
          )

        Minga.Test.SessionCase.send_provider_event(
          session,
          %MingaAgent.Event.AgentEnd{outcome: outcome}
        )

        assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      end

      bg_target = Path.join(dir, "compact-bg-target")
      assert :ok = Session.compact(session, await: false)
      assert_receive {:summary_held, bg_worker}

      bg_queued =
        final_state
        |> Map.put(:last_conversation, "other-conversation")
        |> ProjectMove.handle_tool_request(session_id, bg_target, true)
        |> await_event()
        |> await_event()

      assert ProjectMove.pending_tool_moves(bg_queued) == %{session_id => bg_target}

      send(bg_worker, {:release_summary, "bg summary"})
      assert_receive {:agent_event, ^session, :compaction_settled}

      bg_drained =
        bg_queued
        |> MingaEditor.Handlers.EventDispatcher.background_conversation_event(
          session_id,
          session,
          :compaction_settled
        )
        |> await_event()
        |> await_event()

      {:ok, canon_bg} = Minga.Project.Root.canonical_path(bg_target)
      assert Session.working_folder(session) == {:project, canon_bg}
      assert ProjectMove.pending_tool_moves(bg_drained) == %{}
    end
  end

  describe "editor event routing across two conversations" do
    test "AC1: approved move completes when user switches chats before or after move request arrives",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a,
        session_b: session_b,
        scratch_b: scratch_b
      } = setup_two_scratch_conversations(dir)

      outside =
        Path.join(System.tmp_dir!(), "minga-ac1-proj-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(outside) end)
      target_a = Path.join(outside, "switched-after-request")
      repo_b = Path.join(dir, "repo-b")
      File.mkdir_p!(Path.join(repo_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, root_b} = Minga.Project.Root.directory(canon_b)
      Project.add(state.interaction.project_server, canon_b)
      {:ok, _snap} = Project.activate(state.interaction.project_server, root_b)

      state = MingaEditor.FileTree.Freshness.update_project_root(state, canon_b)

      # Move request arrives while A is active, then user switches to B before A settles.
      after_switch =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> ConversationWorkflow.open(id_b)

      assert Conversations.focused_id(after_switch) == id_b
      assert ProjectMove.pending_tool_moves(after_switch) == %{id_a => target_a}

      # A settles in the background through normal editor events.
      after_a_settled =
        after_switch
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> dispatch_editor_event({:agent_event, session_a, {:status_changed, :idle}})
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert Session.working_folder(session_b) == scratch_b

      assert {:ok, %Conversation{project_root: ^canon_a}} =
               Conversations.fetch(after_a_settled, id_a)

      assert canon_a in Project.known_projects(after_a_settled.interaction.project_server)
      assert Project.root(after_a_settled.interaction.project_server) == canon_b
      assert after_a_settled.workspace.file_tree.project_root == canon_b
      assert ProjectMove.pending_tool_moves(after_a_settled) == %{}

      # Switch to B before {:move_to_project_requested, ...} arrives, then settle via :status_changed alone.
      %{
        state: state2,
        id_a: id_a2,
        id_b: id_b2,
        session_a: session_a2,
        session_b: session_b2,
        scratch_b: scratch_b2
      } = setup_two_scratch_conversations(dir)

      target_a2 = Path.join(dir, "switched-before-request")

      moved2 =
        state2
        |> ConversationWorkflow.open(id_b2)
        |> dispatch_editor_event(
          {:agent_event, session_a2, {:move_to_project_requested, id_a2, target_a2, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a2, {:status_changed, :idle}})
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_a2} = Minga.Project.Root.canonical_path(target_a2)
      assert Session.working_folder(session_a2) == {:project, canon_a2}
      assert Session.working_folder(session_b2) == scratch_b2
      assert ProjectMove.pending_tool_moves(moved2) == %{}
    end

    test "AC3: another chat settling leaves the approved move assigned to the original conversation",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a,
        session_b: session_b,
        scratch_a: scratch_a,
        scratch_b: scratch_b
      } = setup_two_scratch_conversations(dir)

      target_a = Path.join(dir, "remains-for-a")

      after_b_settled =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event({:agent_event, session_b, {:display_status_changed, :idle}})
        |> dispatch_editor_event({:agent_event, session_b, {:status_changed, :idle}})

      refute_received {:project_move_event, _}
      assert Session.working_folder(session_a) == scratch_a
      assert Session.working_folder(session_b) == scratch_b
      assert ProjectMove.pending_tool_moves(after_b_settled) == %{id_a => target_a}

      # Originating session A later settles in :error and completes its queued move.
      after_a_settled =
        after_b_settled
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :error}})
        |> dispatch_editor_event({:agent_event, session_a, {:status_changed, :error}})
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert Session.working_folder(session_b) == scratch_b
      assert ProjectMove.pending_tool_moves(after_a_settled) == %{}
    end

    test "ignores move_to_project_requested whose session_id does not match the emitting session pid",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_b: session_b
      } = setup_two_scratch_conversations(dir)

      target = Path.join(dir, "spoofed-target")

      unchanged =
        state
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, session_b, {:move_to_project_requested, id_a, target, true}}
        )

      assert ProjectMove.pending_tool_moves(unchanged) == %{}
      refute_received {:project_move_event, _}
    end

    test "AC2: retains scratch confirmation while in another chat and opens it when returning to the originating chat",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a,
        session_b: session_b,
        scratch_b: scratch_b,
        dir_a: dir_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_a = Path.join(dir, "scratch-confirm-return")

      settled_while_in_b =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert settled_while_in_b.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(settled_while_in_b), id_a)
      assert settled_while_in_b.shell_runtime.state.notice.message =~ "switch back to that chat"

      # Switching back to A opens the retained MoveToProjectConfirm prompt and keeps it pending until answered.
      returned = ConversationWorkflow.open(settled_while_in_b, id_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               returned.shell_runtime.state.modal

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(returned), id_a)

      moved =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(returned), context)
        |> await_editor_move_event()

      assert ProjectMove.pending_scratch_confirmations(moved) == %{}

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert Session.working_folder(session_b) == scratch_b
      assert File.exists?(Path.join(canon_a, "proto.ex"))
      refute File.exists?(dir_a)
      assert moved.shell_runtime.state.notice.message =~ "moved chat and scratch files"
    end

    test "AC2: retains scratch confirmation while another modal is open and shows it once the modal closes",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"draft.txt", "hello"}])

      target_a = Path.join(dir, "scratch-confirm-modal-blocked")

      # Open an unrelated prompt modal before A settles.
      blocked_state = PromptUI.open(state, MovePrompt, default: "")

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               blocked_state.shell_runtime.state.modal

      settled_while_modal_open =
        blocked_state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      # Active modal was not clobbered; confirmation is retained and user was told why.
      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               settled_while_modal_open.shell_runtime.state.modal

      assert Map.has_key?(
               ProjectMove.pending_scratch_confirmations(settled_while_modal_open),
               id_a
             )

      assert settled_while_modal_open.shell_runtime.state.notice.message =~
               "close the active modal"

      # Cancelling the blocking prompt via normal Escape key input opens the retained confirmation.
      unblocked = Router.route_key(settled_while_modal_open, 27, 0)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               unblocked.shell_runtime.state.modal

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(unblocked), id_a)

      # Pressing Escape on MoveToProjectConfirm cancels and clears the retained confirmation.
      cancelled = Router.route_key(unblocked, 27, 0)
      assert cancelled.shell_runtime.state.modal == :none
      assert ProjectMove.pending_scratch_confirmations(cancelled) == %{}
      assert cancelled.shell_runtime.state.notice.message =~ "cancelled"

      # Pressing Ctrl-G (Interrupt) on an open MoveToProjectConfirm also cancels and does not reopen it.
      reprompted =
        cancelled
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               reprompted.shell_runtime.state.modal

      ctrl_g_cancelled = Router.route_key(reprompted, 7, 0)
      assert ctrl_g_cancelled.shell_runtime.state.modal == :none
      assert ProjectMove.pending_scratch_confirmations(ctrl_g_cancelled) == %{}
      assert ctrl_g_cancelled.agent_connection.project_move_requests == %{}
    end

    test "AC2: retains scratch confirmation during pending_quit and disk conflict, showing once cleared",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"notes.md", "notes"}])

      target_a = Path.join(dir, "scratch-confirm-quit-conflict")

      # Blocked by pending_quit
      quit_state = %{
        state
        | session:
            EditorSessionState.request_quit(state.session, QuitPrompt.at_stake(:editor, 1, []))
      }

      after_quit_block =
        quit_state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_quit_block), id_a)
      assert after_quit_block.shell_runtime.state.notice.message =~ "resolve the quit prompt"

      unblocked_from_quit = BufferManagement.cancel_pending_quit(after_quit_block)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               unblocked_from_quit.shell_runtime.state.modal

      # Also test conflict modal preemption and resolution.
      buf = start_supervised!({BufferProcess, content: "conflict"})
      conflict_state = ModalWorkflow.open(state, {:conflict, Conflict.new(buf, "disk conflict")})

      after_conflict_block =
        conflict_state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_conflict_block), id_a)

      assert after_conflict_block.shell_runtime.state.notice.message =~
               "resolve the file conflict"

      resolved = ModalWorkflow.resolve_conflict(after_conflict_block, buf)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               resolved.shell_runtime.state.modal
    end

    test "AC2: dismissing a stale conflict via Escape or Ctrl-G does not cancel the retained scratch confirmation",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"notes.md", "notes"}])

      target_a = Path.join(dir, "stale-conflict-resume")

      # 1. Escape on a stale conflict opens MoveToProjectConfirm cleanly without cancelling it.
      {:ok, dead_buf_esc} = BufferProcess.start_link(content: "stale-esc")

      stale_esc =
        state
        |> ModalWorkflow.open({:conflict, Conflict.new(dead_buf_esc, "stale disk conflict")})
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(stale_esc), id_a)
      :ok = GenServer.stop(dead_buf_esc)

      after_esc_route = Router.route_key(stale_esc, 27, 0)
      assert after_esc_route.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_esc_route), id_a)

      after_esc = Router.dispatch(stale_esc, 27, 0)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               after_esc.shell_runtime.state.modal

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_esc), id_a)

      # 2. Ctrl-G on a stale conflict also opens MoveToProjectConfirm cleanly without cancelling it.
      {:ok, dead_buf_ctrl_g} = BufferProcess.start_link(content: "stale-ctrl-g")

      stale_ctrl_g =
        state
        |> ModalWorkflow.open({:conflict, Conflict.new(dead_buf_ctrl_g, "stale disk conflict")})
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      :ok = GenServer.stop(dead_buf_ctrl_g)

      after_ctrl_g_route = Router.route_key(stale_ctrl_g, 7, 0)
      assert after_ctrl_g_route.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_ctrl_g_route), id_a)

      after_ctrl_g = Router.dispatch(stale_ctrl_g, 7, 0)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               after_ctrl_g.shell_runtime.state.modal

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(after_ctrl_g), id_a)
    end

    test "AC2: tells the user when retained scratch confirmation cannot be shown because the session ended or shell lacks prompts",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_a = Path.join(dir, "scratch-session-ended")

      retained =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(retained), id_a)

      stopped =
        dispatch_editor_event(
          retained,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_a, pid: session_a, reason: :normal}}
        )

      assert ProjectMove.pending_scratch_confirmations(stopped) == %{}
      assert stopped.shell_runtime.state.notice.message =~ "session ended"

      # Unsupported shell cannot open prompts, so it reports why instead of silently dropping.
      %{
        state: state2,
        id_a: id_a2,
        session_a: session_a2
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      unsupported_shell = %{
        state2
        | shell_runtime: %{state2.shell_runtime | state: :non_traditional}
      }

      told =
        unsupported_shell
        |> dispatch_editor_event(
          {:agent_event, session_a2, {:move_to_project_requested, id_a2, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a2, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert ProjectMove.pending_scratch_confirmations(told) == %{}

      assert told.render.message_store.rows
             |> :gb_trees.values()
             |> Enum.any?(&(&1.text =~ "no prompt modal"))
    end

    test "AC2: cancelling an application quit dialog shows a retained scratch confirmation",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_a = Path.join(dir, "scratch-app-quit-cancel")

      {:started, app_session} = EditorSessionState.begin_application_quit(state.session, 42)
      {:ok, app_session} = EditorSessionState.await_application_quit_decision(app_session, 42)

      app_session =
        EditorSessionState.request_quit(
          app_session,
          QuitPrompt.at_stake({:application, 42}, 1, [])
        )

      blocked =
        %{state | session: app_session}
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(blocked), id_a)
      assert blocked.shell_runtime.state.notice.message =~ "resolve the quit prompt"

      resumed = BufferManagement.handle_application_quit_decision(blocked, 42, :cancel)

      assert resumed.session.pending_quit == nil
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(resumed), id_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               resumed.shell_runtime.state.modal
    end

    test "dismisses or retires an open MoveToProjectConfirm on stop, superseded move request, and chat switch",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_1 = Path.join(dir, "scratch-open-stop")
      target_2 = Path.join(dir, "scratch-superseded")

      prompted =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               prompted.shell_runtime.state.modal

      # Stopping the session while MoveToProjectConfirm is open dismisses it and notifies the user.
      stopped =
        dispatch_editor_event(
          prompted,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_a, pid: session_a, reason: :normal}}
        )

      assert stopped.shell_runtime.state.modal == :none
      assert ProjectMove.pending_scratch_confirmations(stopped) == %{}
      assert stopped.shell_runtime.state.notice.message =~ "session ended"

      # Re-confirming with an obsolete pending struct after stop is a safe no-op.
      assert ProjectMove.confirm_scratch_move(stopped, context.pending, true) == stopped
      refute_received {:project_move_event, _}

      # Confirming without a request_id against a stopped session notifies the user cleanly.
      stale_without_ref = Map.delete(context.pending, :request_id)
      notified = ProjectMove.confirm_scratch_move(stopped, stale_without_ref, true)
      assert notified.shell_runtime.state.notice.message =~ "session ended"
      refute_received {:project_move_event, _}

      # Switching away while MoveToProjectConfirm is open retires it back into retained state.
      switched_away = ConversationWorkflow.open(prompted, id_b)
      assert switched_away.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(switched_away), id_a)

      returned = ConversationWorkflow.open(switched_away, id_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               returned.shell_runtime.state.modal

      # A new move request for the same session dismisses the open stale target_1 confirmation.
      superseded =
        returned
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :thinking}})
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_2, true}}
        )

      assert superseded.shell_runtime.state.modal == :none
      assert ProjectMove.pending_scratch_confirmations(superseded) == %{}
      assert ProjectMove.pending_tool_moves(superseded) == %{id_a => target_2}

      # Switching away and back does not revive target_1, and settling moves to target_2.
      moved_to_target_2 =
        superseded
        |> ConversationWorkflow.open(id_b)
        |> ConversationWorkflow.open(id_a)
        |> then(fn current ->
          assert current.shell_runtime.state.modal == :none
          current
        end)
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context_2}}} =
               moved_to_target_2.shell_runtime.state.modal

      assert elem(context_2.pending.target, 1) == target_2

      done =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(moved_to_target_2), context_2)
        |> await_editor_move_event()

      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)
      assert Session.working_folder(session_a) == {:project, canon_2}
      assert done.shell_runtime.state.notice.message =~ "moved chat and scratch files"
    end

    test "reconciles open and retained scratch confirmations across session restarts and ignores stale old_pid events",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: old_session_a,
        scratch_a: scratch_a,
        dir_a: dir_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      new_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: dir_a]
        )

      third_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: dir_a]
        )

      target_open = Path.join(dir, "scratch-restart-open")

      open_prompt_state =
        state
        |> dispatch_editor_event(
          {:agent_event, old_session_a, {:move_to_project_requested, id_a, target_open, true}}
        )
        |> dispatch_editor_event({:agent_event, old_session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      restarted_open =
        open_prompt_state
        |> Conversations.update(
          id_a,
          &Conversation.refresh_session_pid(&1, old_session_a, new_session_a)
        )
        |> ProjectMove.session_restarted(id_a, old_session_a, new_session_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: open_ctx}}} =
               restarted_open.shell_runtime.state.modal

      assert open_ctx.pending.session == new_session_a

      # Events from the replaced old_session_a pid are ignored after the conversation switches to new_session_a.
      stale_after_restart =
        restarted_open
        |> dispatch_editor_event(
          {:agent_event, old_session_a,
           {:move_to_project_requested, id_a, Path.join(dir, "stale-old-pid"), true}}
        )
        |> dispatch_editor_event({:agent_event, old_session_a, {:status_changed, :idle}})

      assert ProjectMove.pending_tool_moves(stale_after_restart) == %{}
      refute_received {:project_move_event, _}

      # Retained confirmation in the background also updates across restarts (new_session_a -> third_session_a).
      retained_and_restarted =
        stale_after_restart
        |> ConversationWorkflow.open(id_b)
        |> then(fn bg_state ->
          assert Map.has_key?(ProjectMove.pending_scratch_confirmations(bg_state), id_a)

          bg_state
          |> Conversations.update(
            id_a,
            &Conversation.refresh_session_pid(&1, new_session_a, third_session_a)
          )
          |> ProjectMove.session_restarted(id_a, new_session_a, third_session_a)
        end)
        |> ConversationWorkflow.open(id_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: final_ctx}}} =
               retained_and_restarted.shell_runtime.state.modal

      assert final_ctx.pending.session == third_session_a

      done =
        MoveToProjectConfirm.on_submit(
          "y",
          ModalWorkflow.close(retained_and_restarted),
          final_ctx
        )
        |> await_editor_move_event()

      {:ok, canon_open} = Minga.Project.Root.canonical_path(target_open)
      assert Session.working_folder(third_session_a) == {:project, canon_open}
      assert done.shell_runtime.state.notice.message =~ "moved chat and scratch files"
    end

    test "rejects obsolete preparation, busy retry, and confirmation results after a newer move request supersedes them",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_1 = Path.join(dir, "superseded-1")
      target_2 = Path.join(dir, "superseding-2")

      queued_1 =
        dispatch_editor_event(
          state,
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, true}}
        )

      {ref_1, 0} = Map.fetch!(queued_1.agent_connection.project_move_requests, id_a)

      stale_pending = %{
        session: session_a,
        session_id: id_a,
        source: scratch_a,
        target: {:create, target_1},
        scratch_entries: ["proto.ex"],
        origin: :tool,
        request_id: ref_1
      }

      superseded =
        dispatch_editor_event(
          queued_1,
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_2, true}}
        )

      assert ProjectMove.pending_tool_moves(superseded) == %{id_a => target_2}

      # Late worker results from ref_1 must not execute, open a confirmation, or requeue target_1.
      after_stale_events =
        superseded
        |> dispatch_editor_event(
          {:project_move_event,
           {:prepared, id_a, session_a, target_1, :tool, ref_1, 0,
            {:ready, scratch_a, {:create, target_1}}}}
        )
        |> dispatch_editor_event(
          {:project_move_event,
           {:prepared, id_a, session_a, target_1, :tool, ref_1, 0,
            {:prompt_scratch_confirm, stale_pending}}}
        )
        |> dispatch_editor_event(
          {:project_move_event,
           {:prepared, id_a, session_a, target_1, :tool, ref_1, 0, {:error, :session_busy}}}
        )
        |> dispatch_editor_event(
          {:project_move_event,
           {:moved, id_a, target_1, :tool, ref_1, session_a, 0, {:error, :session_busy}}}
        )
        |> dispatch_editor_event(
          {:project_move_event,
           {:moved, id_a, target_1, :tool, ref_1, session_a, 0, {:ok, target_1, true, false}}}
        )
        |> ProjectMove.confirm_scratch_move(stale_pending, true)

      refute_received {:project_move_event, _}
      assert after_stale_events.shell_runtime.state.modal == :none
      assert ProjectMove.pending_scratch_confirmations(after_stale_events) == %{}
      assert ProjectMove.pending_tool_moves(after_stale_events) == %{id_a => target_2}
      assert Session.working_folder(session_a) == scratch_a
    end

    test "retains open MoveToProjectConfirm across a preempting file conflict and reopens it when resolved",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      target_a = Path.join(dir, "scratch-conflict-preempt")

      prompted =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
               prompted.shell_runtime.state.modal

      buf = start_supervised!({BufferProcess, content: "conflict"})
      preempted = ModalWorkflow.open(prompted, {:conflict, Conflict.new(buf, "disk conflict")})

      assert {:conflict, _} = preempted.shell_runtime.state.modal
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(preempted), id_a)

      reopened = ModalWorkflow.resolve_conflict(preempted, buf)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               reopened.shell_runtime.state.modal

      done =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(reopened), context)
        |> await_editor_move_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert File.exists?(Path.join(canon_a, "proto.ex"))
      assert ProjectMove.pending_scratch_confirmations(done) == %{}
    end

    test "does not activate project or show confirmation on an ordinary file tab, and resumes when switching back to the chat tab",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      repo_b = Path.join(dir, "file-tab-repo")
      File.mkdir_p!(Path.join(repo_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, root_b} = Minga.Project.Root.directory(canon_b)
      Project.add(state.interaction.project_server, canon_b)
      {:ok, _snap} = Project.activate(state.interaction.project_server, root_b)

      file_buf = start_supervised!({BufferProcess, content: "ordinary file"})
      file_win = Window.new(1, file_buf, 24, 80)

      file_tab_ws = %SessionState{
        editing: VimState.new(),
        buffers: %Buffers{active: file_buf, list: [file_buf], active_index: 0},
        windows: %Windows{
          tree: WindowTree.new(1),
          map: %{1 => file_win},
          active: 1,
          next_id: 2
        }
      }

      tab_bar =
        Tab.new_file(1, "Chat A")
        |> TabBar.new()
        |> TabBar.update_context(1, TabContext.snapshot(state.workspace))

      {tab_bar, file_tab} = TabBar.add(tab_bar, :file, "notes.ex")

      tab_bar =
        tab_bar
        |> TabBar.update_context(file_tab.id, Map.from_struct(file_tab_ws))
        |> TabBar.switch_to(1)

      shell = TraditionalState.install_tab_bar(state.shell_runtime.state, tab_bar)

      two_tab_state = %{
        state
        | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)
      }

      target_confirm = Path.join(dir, "scratch-tab-switch-confirm")

      # While on the ordinary file tab (where last_conversation is still id_a), A settles with scratch files.
      on_file_tab =
        two_tab_state
        |> TabWorkflow.switch(file_tab.id)
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_confirm, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert on_file_tab.last_conversation == id_a
      assert on_file_tab.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(on_file_tab), id_a)
      assert Project.root(on_file_tab.interaction.project_server) == canon_b
      assert on_file_tab.workspace.file_tree.project_root == canon_b

      # Switching back to the chat tab opens the retained confirmation even though last_conversation did not change.
      back_on_chat_tab = TabWorkflow.switch(on_file_tab, 1)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               back_on_chat_tab.shell_runtime.state.modal

      # Switching back to the file tab retires the open prompt into retained state again.
      away_again = TabWorkflow.switch(back_on_chat_tab, file_tab.id)
      assert away_again.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(away_again), id_a)

      # Answering while on the file tab is rejected because the chat is not currently presented.
      assert ProjectMove.confirm_scratch_move(away_again, context.pending, true) == away_again
      refute_received {:project_move_event, _}

      # Returning to the chat tab and confirming, then switching back to the file tab before completion
      # must still complete the move in the background without switching the file tab's project or file tree.
      resumed_on_chat = TabWorkflow.switch(away_again, 1)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: resumed_ctx}}} =
               resumed_on_chat.shell_runtime.state.modal

      moved_on_file_tab =
        "y"
        |> MoveToProjectConfirm.on_submit(ModalWorkflow.close(resumed_on_chat), resumed_ctx)
        |> TabWorkflow.switch(file_tab.id)
        |> await_editor_move_event()

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_confirm)
      assert Session.working_folder(session_a) == {:project, canon_target}
      assert Project.root(moved_on_file_tab.interaction.project_server) == canon_b
      assert moved_on_file_tab.workspace.file_tree.project_root == canon_b
    end

    test "retries a tool move across multiple settle epochs when busy replies arrive late, and requeues when no settle occurred",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a
      } = setup_two_scratch_conversations(dir)

      target_a = Path.join(dir, "busy-race-retried")

      queued =
        state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> ConversationWorkflow.open(id_b)

      {ref, 0} = Map.fetch!(queued.agent_connection.project_move_requests, id_a)

      # Turn 1 settles while the pending move was popped into a worker that returns :session_busy.
      {_popped, settled_turn_1} = EditorState.pop_pending_project_move(queued, id_a)

      settled_turn_1 =
        dispatch_editor_event(
          settled_turn_1,
          {:agent_event, session_a, {:display_status_changed, :idle}}
        )

      refute_received {:project_move_event, _}
      assert {^ref, 1} = Map.fetch!(settled_turn_1.agent_connection.project_move_requests, id_a)

      # Busy reply from attempt epoch 0 triggers retry #1 at attempt epoch 1.
      first_retry_dispatched =
        dispatch_editor_event(
          settled_turn_1,
          {:project_move_event,
           {:moved, id_a, target_a, :tool, ref, session_a, 0, {:error, :session_busy}}}
        )

      assert_receive {:project_move_event,
                      {:prepared, %{session: ^session_a, ref: ^ref, attempt_epoch: 1}, ^id_a,
                       ^target_a, :tool, {:ready, _, _}}}

      # Turn 2 also settles (epoch 1 -> 2) before retry #1's worker busy reply arrives.
      settled_turn_2 =
        dispatch_editor_event(
          first_retry_dispatched,
          {:agent_event, session_a, {:status_changed, :idle}}
        )

      assert {^ref, 2} = Map.fetch!(settled_turn_2.agent_connection.project_move_requests, id_a)

      # Second busy reply (from attempt epoch 1 < current epoch 2) retries again and succeeds.
      retried_and_moved =
        settled_turn_2
        |> dispatch_editor_event(
          {:project_move_event,
           {:moved, id_a, target_a, :tool, ref, session_a, 1, {:error, :session_busy}}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      assert Session.working_folder(session_a) == {:project, canon_a}
      assert ProjectMove.pending_tool_moves(retried_and_moved) == %{}

      # A busy reply whose attempt_epoch equals the current settle epoch requeues without spinning.
      target_unsettled = Path.join(dir, "busy-race-unsettled")

      %{
        state: state2,
        id_a: id_a2,
        session_a: session_a2
      } = setup_two_scratch_conversations(dir)

      seeded =
        state2
        |> dispatch_editor_event(
          {:agent_event, session_a2, {:move_to_project_requested, id_a2, target_unsettled, true}}
        )

      {ref2, 0} = Map.fetch!(seeded.agent_connection.project_move_requests, id_a2)
      {_popped2, popped_state} = EditorState.pop_pending_project_move(seeded, id_a2)

      settled_once =
        dispatch_editor_event(
          popped_state,
          {:agent_event, session_a2, {:display_status_changed, :idle}}
        )

      assert {^ref2, 1} = Map.fetch!(settled_once.agent_connection.project_move_requests, id_a2)

      requeued =
        dispatch_editor_event(
          settled_once,
          {:project_move_event,
           {:moved, id_a2, target_unsettled, :tool, ref2, session_a2, 1, {:error, :session_busy}}}
        )

      refute_received {:project_move_event, _}
      assert ProjectMove.pending_tool_moves(requeued) == %{id_a2 => target_unsettled}
    end

    test "serializes in-flight execution per session, drains superseding target, and rejects wrong-incarnation moved results",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      # Place targets outside ExUnit's tmp/ dir so Project.add records them in Project.known_projects.
      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-serial-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      repo_b = Path.join(outside_base, "repo-b")
      File.mkdir_p!(Path.join(repo_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, root_b} = Minga.Project.Root.directory(canon_b)
      Project.add(state.interaction.project_server, canon_b)
      {:ok, _snap} = Project.activate(state.interaction.project_server, root_b)

      target_1 = Path.join(outside_base, "serial-target-1")
      target_2 = Path.join(outside_base, "serial-target-2")

      # Start target_1 execution and capture its in-flight {:moved, ...} event before delivery.
      after_prepare_1 =
        state
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      {ref_1, epoch_1} = Map.fetch!(after_prepare_1.agent_connection.project_move_requests, id_a)

      assert {^ref_1, ^session_a, mon_1, ^scratch_a, ^target_1, false, :executing} =
               after_prepare_1.agent_connection.in_flight_project_moves[id_a]

      assert is_reference(mon_1)

      assert_receive {:project_move_event,
                      {:moved, %{ref: ^ref_1, session: ^session_a}, ^id_a, ^target_1, :tool,
                       {:ok, canon_1, true, false}} = moved_event_1}

      # Prompt moves are refused while execution is in flight without displacing ref_1.
      prompt_refused = ProjectMove.open(after_prepare_1)
      assert prompt_refused.shell_runtime.state.notice.message =~ "already in progress"
      submitted_refused = ProjectMove.submit_target(prompt_refused, target_2)
      assert submitted_refused.shell_runtime.state.notice.message =~ "already in progress"

      assert submitted_refused.agent_connection.in_flight_project_moves[id_a] ==
               {ref_1, session_a, mon_1, scratch_a, target_1, false, :executing}

      assert submitted_refused.agent_connection.project_move_requests[id_a] == {ref_1, epoch_1}

      # Switch away to chat B, then send a superseding tool move to target_2 while target_1 is still in flight.
      superseded_in_bg =
        after_prepare_1
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_2, true}}
        )

      # target_2 is queued and does not start concurrently with in-flight target_1.
      refute_received {:project_move_event, _}
      assert ProjectMove.pending_tool_moves(superseded_in_bg) == %{id_a => target_2}

      {ref_2, 0} = Map.fetch!(superseded_in_bg.agent_connection.project_move_requests, id_a)
      assert ref_2 != ref_1

      # Delivering target_1's completion registers canon_1 without hijacking active project, then drains target_2.
      drained = dispatch_editor_event(superseded_in_bg, {:project_move_event, moved_event_1})

      assert {:ok, conv_after_1} = Conversations.fetch(drained, id_a)
      assert conv_after_1.project_root == canon_1
      assert Project.root(drained.interaction.project_server) == canon_b
      assert drained.workspace.file_tree.project_root == canon_b

      assert_receive {:project_move_event,
                      {:prepared, %{ref: ^ref_2, session: ^session_a}, ^id_a, ^target_2, :tool, _}} =
                       prep_2_msg

      done =
        drained
        |> dispatch_editor_event(prep_2_msg)
        |> await_editor_move_event()

      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)
      assert Session.working_folder(session_a) == {:project, canon_2}
      assert {:ok, conv_after_2} = Conversations.fetch(done, id_a)
      assert conv_after_2.project_root == canon_2
      assert done.agent_connection.in_flight_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done) == %{}
      assert Project.root(done.interaction.project_server) == canon_b
      assert done.workspace.file_tree.project_root == canon_b

      known_paths = Project.known_projects(done.interaction.project_server)
      assert canon_1 in known_paths
      assert canon_2 in known_paths

      # A late duplicate {:moved, ...} from ref_1 is ignored completely.
      after_late = dispatch_editor_event(done, {:project_move_event, moved_event_1})
      assert {:ok, conv_after_late} = Conversations.fetch(after_late, id_a)
      assert conv_after_late.project_root == canon_2
      assert Project.root(after_late.interaction.project_server) == canon_b

      # A late {:moved, ...} from a replaced session pid after restart is also ignored.
      new_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      restarted_state =
        after_late
        |> Conversations.update(
          id_a,
          &Conversation.refresh_session_pid(&1, session_a, new_session_a)
        )
        |> ProjectMove.session_restarted(id_a, session_a, new_session_a)
        |> dispatch_editor_event(
          {:project_move_event,
           {:moved, id_a, target_1, :tool, ref_2, session_a, 0, {:ok, canon_1, false, false}}}
        )

      assert {:ok, conv_restarted} = Conversations.fetch(restarted_state, id_a)
      assert conv_restarted.project_root == canon_2
      assert Session.working_folder(new_session_a) == {:project, canon_2}

      # Restarting while an execution is actively in flight retires the dead in-flight move and ignores its late result.
      target_3 = Path.join(outside_base, "serial-target-3")

      in_flight_before_restart =
        restarted_state
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, new_session_a, {:move_to_project_requested, id_a, target_3, true}}
        )
        |> await_editor_move_event()

      {ref_3, _epoch_3} =
        Map.fetch!(in_flight_before_restart.agent_connection.project_move_requests, id_a)

      assert {^ref_3, ^new_session_a, mon_3, {:project, ^canon_2}, ^target_3, false, :executing} =
               in_flight_before_restart.agent_connection.in_flight_project_moves[id_a]

      assert is_reference(mon_3)

      assert_receive {:project_move_event,
                      {:moved, %{ref: ^ref_3, session: ^new_session_a}, ^id_a, ^target_3, :tool,
                       {:ok, _canon_3, true, false}} = late_old_incarnation_move}

      third_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      after_live_restart =
        in_flight_before_restart
        |> Conversations.update(
          id_a,
          &Conversation.refresh_session_pid(&1, new_session_a, third_session_a)
        )
        |> ProjectMove.session_restarted(id_a, new_session_a, third_session_a)
        |> await_editor_move_event()

      assert after_live_restart.agent_connection.in_flight_project_moves == %{}
      assert Map.get(after_live_restart.agent_connection.project_move_requests, id_a) == nil
      assert after_live_restart.shell_runtime.state.notice.message =~ "interrupted"

      after_stale_incarnation =
        dispatch_editor_event(
          after_live_restart,
          {:project_move_event, late_old_incarnation_move}
        )

      assert {:ok, conv_third} = Conversations.fetch(after_stale_incarnation, id_a)
      assert conv_third.project_root == canon_2
      assert Session.working_folder(third_session_a) == {:project, canon_2}
    end

    test "clears in_flight_project_moves on worker exception and external :kill, and drains queued replacements",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a,
        session_b: session_b,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      idle_state =
        dispatch_editor_event(
          state,
          {:agent_event, session_a, {:display_status_changed, :idle}}
        )

      # 1. Worker exception inside execute_move_io emits an error event and clears in_flight_project_moves.
      crash_target = Path.join(dir, "crash-target")
      File.mkdir_p!(crash_target)

      bad_pending = %{
        session: session_a,
        session_id: id_a,
        source: {:scratch, :invalid_source},
        target: {:existing, crash_target},
        scratch_entries: ["proto.ex"],
        origin: :prompt
      }

      after_crash =
        ProjectMove.confirm_scratch_move(idle_state, bad_pending, true)
        |> await_editor_move_event()

      assert after_crash.agent_connection.in_flight_project_moves == %{}
      assert Map.get(after_crash.agent_connection.project_move_requests, id_a) == nil
      assert after_crash.shell_runtime.state.notice.message =~ ":invalid_folder"
      refute_received {:DOWN, _, :process, _, _}

      reopened_after_crash = after_crash |> ProjectMove.open() |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               reopened_after_crash.shell_runtime.state.modal

      # 2. External :kill of a blocked execution worker clears in_flight_project_moves via :DOWN.
      parent = self()

      blocking_session =
        spawn_link(fn -> blocking_session_loop(parent, scratch_a, true) end)

      on_exit(fn -> send(blocking_session, :stop) end)

      id_k = "session-kill-#{System.unique_integer([:positive])}"
      target_kill = Path.join(dir, "killed-worker-target")
      target_next = Path.join(dir, "drained-after-kill-target")

      kill_state =
        attach_session(make_state(dir), id_k, blocking_session)
        |> attach_session(id_b, session_b)
        |> ConversationWorkflow.open(id_k)

      in_flight_kill =
        kill_state
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_k, target_kill, true}}
        )
        |> await_editor_move_event()

      {ref_kill, _epoch_kill} =
        Map.fetch!(in_flight_kill.agent_connection.project_move_requests, id_k)

      assert {^ref_kill, ^blocking_session, mon_kill, ^scratch_a, ^target_kill, false, :executing} =
               in_flight_kill.agent_connection.in_flight_project_moves[id_k]

      assert_receive {:change_working_folder_blocked, worker_1, _}
      Process.exit(worker_1, :kill)
      assert_receive {:DOWN, ^mon_kill, :process, ^worker_1, :killed} = down_msg_1

      {:noreply, awaiting_reconcile} = MingaEditor.handle_info(down_msg_1, in_flight_kill)
      after_kill_no_queue = await_editor_move_event(awaiting_reconcile)

      assert after_kill_no_queue.agent_connection.in_flight_project_moves == %{}
      assert Map.get(after_kill_no_queue.agent_connection.project_move_requests, id_k) == nil
      assert after_kill_no_queue.shell_runtime.state.notice.message =~ "move worker failed"

      reopened_after_kill =
        after_kill_no_queue |> ProjectMove.open() |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               reopened_after_kill.shell_runtime.state.modal

      # 3. External :kill while a superseding tool move is queued clears in-flight and drains the replacement.
      send(blocking_session, :rearm_block)

      in_flight_2 =
        after_kill_no_queue
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_k, target_kill, true}}
        )
        |> await_editor_move_event()

      {_ref_kill_2, ^blocking_session, mon_2, _src, ^target_kill, false, :executing} =
        in_flight_2.agent_connection.in_flight_project_moves[id_k]

      assert_receive {:change_working_folder_blocked, worker_2, _}

      superseded_2 =
        in_flight_2
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_k, target_next, true}}
        )

      assert ProjectMove.pending_tool_moves(superseded_2) == %{id_k => target_next}

      Process.exit(worker_2, :kill)
      assert_receive {:DOWN, ^mon_2, :process, ^worker_2, :killed} = down_msg_2

      {:noreply, drained_after_kill} = MingaEditor.handle_info(down_msg_2, superseded_2)

      done =
        drained_after_kill
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_next} = Minga.Project.Root.canonical_path(target_next)
      assert done.agent_connection.in_flight_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done) == %{}
      assert Session.working_folder(blocking_session) == {:project, canon_next}
    end

    test "keeps in_flight_project_moves occupied during crash reconcile and recovers if reconcile task itself is killed",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_b: id_b,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      parent = self()

      blocking_session =
        spawn_link(fn -> blocking_session_loop(parent, scratch_a, :block_reconcile) end)

      on_exit(fn -> send(blocking_session, :stop) end)

      id_r = "session-reconcile-lock-#{System.unique_integer([:positive])}"
      target_1 = Path.join(dir, "reconcile-target-1")
      target_2 = Path.join(dir, "reconcile-target-2")

      in_flight =
        base_state
        |> attach_session(id_r, blocking_session)
        |> ConversationWorkflow.open(id_r)
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_r, target_1, true}}
        )
        |> await_editor_move_event()

      {ref_1, ^blocking_session, mon_1, ^scratch_a, ^target_1, false, :executing} =
        in_flight.agent_connection.in_flight_project_moves[id_r]

      assert_receive {:change_working_folder_blocked, worker_1, _}
      Process.exit(worker_1, :kill)
      assert_receive {:DOWN, ^mon_1, :process, ^worker_1, :killed} = down_worker

      {:noreply, crash_reconciling} = MingaEditor.handle_info(down_worker, in_flight)

      assert {^ref_1, ^blocking_session, rec_mon, ^scratch_a, ^target_1, false,
              {:crash_reconciling, :killed}} =
               crash_reconciling.agent_connection.in_flight_project_moves[id_r]

      assert_receive {:working_folder_blocked, reconcile_pid}

      # While crash-reconcile is running, prompt moves refuse and superseding tool moves stay queued.
      assert ProjectMove.open(crash_reconciling).shell_runtime.state.notice.message =~
               "already in progress"

      queued_during_reconcile =
        crash_reconciling
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_r, target_2, true}}
        )

      refute_received {:project_move_event, _}
      assert ProjectMove.pending_tool_moves(queued_during_reconcile) == %{id_r => target_2}

      # Killing the crash-reconcile task itself clears in_flight_project_moves and drains target_2.
      Process.exit(reconcile_pid, :kill)
      assert_receive {:DOWN, ^rec_mon, :process, ^reconcile_pid, :killed} = down_reconcile

      {:noreply, drained_after_reconcile_kill} =
        MingaEditor.handle_info(down_reconcile, queued_during_reconcile)

      done =
        drained_after_reconcile_kill
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)
      assert done.agent_connection.in_flight_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done) == %{}
      assert Session.working_folder(blocking_session) == {:project, canon_2}

      # When crash-reconcile completes normally after blocking, queued replacements drain in sequence.
      target_3 = Path.join(dir, "reconcile-target-3")
      target_4 = Path.join(dir, "reconcile-target-4")
      send(blocking_session, :rearm_reconcile_block)

      in_flight_normal =
        done
        |> ConversationWorkflow.open(id_r)
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_r, target_3, true}}
        )
        |> await_editor_move_event()

      {_ref_3, ^blocking_session, mon_3, _src_3, ^target_3, false, :executing} =
        in_flight_normal.agent_connection.in_flight_project_moves[id_r]

      assert_receive {:change_working_folder_blocked, worker_3, _}
      Process.exit(worker_3, :kill)
      assert_receive {:DOWN, ^mon_3, :process, ^worker_3, :killed} = down_worker_3

      {:noreply, reconciling_normal} = MingaEditor.handle_info(down_worker_3, in_flight_normal)
      assert_receive {:working_folder_blocked, _reconcile_pid_normal}

      queued_normal =
        reconciling_normal
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, blocking_session, {:move_to_project_requested, id_r, target_4, true}}
        )

      refute_received {:project_move_event, _}
      send(blocking_session, :unblock_reconcile)

      done_normal =
        queued_normal
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_4} = Minga.Project.Root.canonical_path(target_4)
      assert done_normal.agent_connection.in_flight_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done_normal) == %{}
      assert Session.working_folder(blocking_session) == {:project, canon_4}
    end

    test "reconciles conversation and project when a worker crashes or fails scratch transfer after Session commits",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_b: id_b,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule Proto do end"}])

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-post-commit-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      repo_b = Path.join(outside_base, "repo-b")
      File.mkdir_p!(Path.join(repo_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, root_b} = Minga.Project.Root.directory(canon_b)
      Project.add(base_state.interaction.project_server, canon_b)
      {:ok, _snap} = Project.activate(base_state.interaction.project_server, root_b)

      parent = self()

      # 1. Background chat worker commits new_folder on the Session and is killed before replying.
      id_k = "session-post-commit-kill-#{System.unique_integer([:positive])}"
      {:scratch, dir_k} = scratch_k = WorkingFolder.scratch(id_k)
      on_exit(fn -> File.rm_rf(dir_k) end)

      post_commit_kill_session =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_k, :commit_before_block)
        end)

      on_exit(fn -> send(post_commit_kill_session, :stop) end)

      target_committed = Path.join(outside_base, "committed-then-killed")

      kill_state =
        base_state
        |> attach_session(id_k, post_commit_kill_session)
        |> ConversationWorkflow.open(id_b)
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)

      in_flight =
        kill_state
        |> dispatch_editor_event(
          {:agent_event, post_commit_kill_session,
           {:move_to_project_requested, id_k, target_committed, true}}
        )
        |> await_editor_move_event()

      {_ref, ^post_commit_kill_session, mon, _src, ^target_committed, false, :executing} =
        in_flight.agent_connection.in_flight_project_moves[id_k]

      assert_receive {:change_working_folder_blocked, worker_pid, {:project, canon_committed}}
      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, ^mon, :process, ^worker_pid, :killed} = down_msg

      {:noreply, awaiting} = MingaEditor.handle_info(down_msg, in_flight)
      reconciled = await_editor_move_event(awaiting)

      assert {:ok, conv_k} = Conversations.fetch(reconciled, id_k)
      assert conv_k.project_root == canon_committed
      assert canon_committed in Project.known_projects(reconciled.interaction.project_server)
      # Background crash reconciliation must not hijack active chat B's project or file tree.
      assert Project.root(reconciled.interaction.project_server) == canon_b
      assert reconciled.workspace.file_tree.project_root == canon_b
      assert reconciled.shell_runtime.state.notice.message =~ "Moved chat to"
      assert reconciled.shell_runtime.state.notice.message =~ "move worker failed"

      # 2. Background :working_folder_changed event reconciles conversation and known projects without hijacking.
      target_wfc = Path.join(outside_base, "working-folder-changed")
      File.mkdir_p!(Path.join(target_wfc, ".git"))
      {:ok, canon_wfc} = Minga.Project.Root.canonical_path(target_wfc)

      after_wfc =
        dispatch_editor_event(
          reconciled,
          {:agent_event, post_commit_kill_session,
           {:working_folder_changed, id_k, {:project, canon_wfc}}}
        )

      assert {:ok, conv_wfc} = Conversations.fetch(after_wfc, id_k)
      assert conv_wfc.project_root == canon_wfc
      assert canon_wfc in Project.known_projects(after_wfc.interaction.project_server)
      assert Project.root(after_wfc.interaction.project_server) == canon_b
      assert after_wfc.workspace.file_tree.project_root == canon_b

      # 3. Post-commit scratch collision after Session commits reconciles active project and keeps scratch intact.
      collision_session =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_a, :collide_on_commit)
        end)

      on_exit(fn -> send(collision_session, :stop) end)

      id_c = "session-post-commit-collision-#{System.unique_integer([:positive])}"
      target_collision = Path.join(outside_base, "committed-then-scratch-collided")
      File.mkdir_p!(Path.join(target_collision, ".git"))
      {:ok, canon_collision} = Minga.Project.Root.canonical_path(target_collision)

      collision_state =
        after_wfc
        |> attach_session(id_c, collision_session)
        |> ConversationWorkflow.open(id_c)
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)

      prompted =
        collision_state
        |> dispatch_editor_event(
          {:agent_event, collision_session,
           {:move_to_project_requested, id_c, target_collision, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: confirm_ctx}}} =
               prompted.shell_runtime.state.modal

      after_collision =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), confirm_ctx)
        |> await_editor_move_event()

      assert {:ok, conv_c} = Conversations.fetch(after_collision, id_c)
      assert conv_c.project_root == canon_collision
      assert Project.root(after_collision.interaction.project_server) == canon_collision
      assert after_collision.workspace.file_tree.project_root == canon_collision
      assert File.exists?(Path.join(elem(scratch_a, 1), "proto.ex"))
      assert after_collision.shell_runtime.state.notice.message =~ "Moved chat to"
      assert after_collision.shell_runtime.state.notice.message =~ "scratch transfer failed"
    end

    test "reconciles committed folder and live status across restart for executing and queued background moves",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_a: id_a,
        id_b: id_b,
        session_a: old_session_a,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-restart-reconcile-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      repo_b = Path.join(outside_base, "repo-b")
      File.mkdir_p!(Path.join(repo_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, root_b} = Minga.Project.Root.directory(canon_b)
      Project.add(base_state.interaction.project_server, canon_b)
      {:ok, _snap} = Project.activate(base_state.interaction.project_server, root_b)

      # 1. Queued move on a busy background chat resumes immediately when replacement restarts :idle.
      target_queued = Path.join(outside_base, "queued-after-restart")

      bg_queued =
        base_state
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)
        |> dispatch_editor_event(
          {:agent_event, old_session_a, {:move_to_project_requested, id_a, target_queued, true}}
        )
        |> ConversationWorkflow.open(id_b)

      assert ProjectMove.pending_tool_moves(bg_queued) == %{id_a => target_queued}
      assert {:ok, %{status: :thinking}} = Conversations.fetch(bg_queued, id_a)

      new_idle_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: elem(scratch_a, 1)]
        )

      # Simulate session restart in background without manually sending an extra :idle status event.
      resumed =
        bg_queued
        |> Conversations.update(
          id_a,
          &Conversation.refresh_session_pid(&1, old_session_a, new_idle_session_a)
        )
        |> ProjectMove.session_restarted(id_a, old_session_a, new_idle_session_a)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_queued} = Minga.Project.Root.canonical_path(target_queued)

      assert {:ok, %{status: :idle, project_root: ^canon_queued}} =
               Conversations.fetch(resumed, id_a)

      assert Session.working_folder(new_idle_session_a) == {:project, canon_queued}
      assert ProjectMove.pending_tool_moves(resumed) == %{}
      assert canon_queued in Project.known_projects(resumed.interaction.project_server)
      assert Project.root(resumed.interaction.project_server) == canon_b
      assert resumed.workspace.file_tree.project_root == canon_b

      # 2. Executing background move that already committed before restart reconciles without error.
      parent = self()
      id_c = "session-restart-committed-#{System.unique_integer([:positive])}"
      {:scratch, dir_c} = scratch_c = WorkingFolder.scratch(id_c)
      on_exit(fn -> File.rm_rf(dir_c) end)

      blocking_c = spawn_link(fn -> blocking_session_loop(parent, scratch_c, true) end)
      on_exit(fn -> send(blocking_c, :stop) end)

      target_committed = Path.join(outside_base, "committed-across-restart")
      File.mkdir_p!(Path.join(target_committed, ".git"))
      {:ok, canon_committed} = Minga.Project.Root.canonical_path(target_committed)

      in_flight_c =
        resumed
        |> attach_session(id_c, blocking_c)
        |> ConversationWorkflow.open(id_b)
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_b)
        |> dispatch_editor_event(
          {:agent_event, blocking_c, {:move_to_project_requested, id_c, target_committed, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_c, _}

      replacement_c =
        start_session(
          session_id: id_c,
          provider_opts: [
            working_folder: {:project, canon_committed},
            project_root: canon_committed
          ]
        )

      reconciled_c =
        in_flight_c
        |> Conversations.update(
          id_c,
          &Conversation.refresh_session_pid(&1, blocking_c, replacement_c)
        )
        |> ProjectMove.session_restarted(id_c, blocking_c, replacement_c)
        |> await_editor_move_event()

      assert reconciled_c.agent_connection.in_flight_project_moves == %{}
      assert {:ok, %{project_root: ^canon_committed}} = Conversations.fetch(reconciled_c, id_c)
      assert canon_committed in Project.known_projects(reconciled_c.interaction.project_server)
      assert Project.root(reconciled_c.interaction.project_server) == canon_b
      assert reconciled_c.workspace.file_tree.project_root == canon_b
      assert reconciled_c.shell_runtime.state.notice.message =~ "Moved chat to"
    end

    test "restart reconciliation skips stale status/folder updates when newer events arrived, preserves :approval_waiting, and never mislabels unrelated folders",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_a: id_a,
        id_b: id_b,
        session_a: old_session_a,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-stale-reconcile-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      repo_newer = Path.join(outside_base, "repo-newer")
      repo_unrelated = Path.join(outside_base, "repo-unrelated")
      File.mkdir_p!(Path.join(repo_newer, ".git"))
      File.mkdir_p!(Path.join(repo_unrelated, ".git"))
      {:ok, canon_newer} = Minga.Project.Root.canonical_path(repo_newer)
      {:ok, canon_unrelated} = Minga.Project.Root.canonical_path(repo_unrelated)

      # 1. Newer status and folder events arriving on new_pid before {:session_restarted_reconciled, ...} are preserved.
      target_queued = Path.join(outside_base, "stale-queued")

      bg_queued =
        base_state
        |> dispatch_editor_event(
          {:agent_event, old_session_a, {:move_to_project_requested, id_a, target_queued, true}}
        )
        |> ConversationWorkflow.open(id_b)

      new_session_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: elem(scratch_a, 1)]
        )

      restarted_before_reconcile =
        bg_queued
        |> Conversations.update(
          id_a,
          &Conversation.refresh_session_pid(&1, old_session_a, new_session_a)
        )
        |> ProjectMove.session_restarted(id_a, old_session_a, new_session_a)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_a, ^new_session_a, _, _, _, _, _}} =
                       stale_reconcile_msg

      # Newer turn status (:thinking) and working folder change arrive on new_session_a first.
      with_newer_events =
        restarted_before_reconcile
        |> dispatch_editor_event({:agent_event, new_session_a, {:status_changed, :thinking}})
        |> dispatch_editor_event(
          {:agent_event, new_session_a, {:working_folder_changed, id_a, {:project, canon_newer}}}
        )
        |> dispatch_editor_event(stale_reconcile_msg)

      refute_received {:project_move_event, _}

      assert {:ok, %{status: :thinking, project_root: ^canon_newer}} =
               Conversations.fetch(with_newer_events, id_a)

      # 2. :approval_waiting display_status on new_pid is preserved and keeps queued moves deferred.
      parent = self()
      id_aw = "session-approval-waiting-#{System.unique_integer([:positive])}"
      {:scratch, dir_aw} = scratch_aw = WorkingFolder.scratch(id_aw)
      on_exit(fn -> File.rm_rf(dir_aw) end)

      old_aw = spawn_link(fn -> blocking_session_loop(parent, scratch_aw, false) end)
      on_exit(fn -> send(old_aw, :stop) end)

      new_aw =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_aw, :approval_waiting)
        end)

      on_exit(fn -> send(new_aw, :stop) end)

      target_aw = Path.join(outside_base, "approval-waiting-target")

      aw_queued =
        with_newer_events
        |> attach_session(id_aw, old_aw)
        |> Conversations.update(id_aw, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, old_aw, {:move_to_project_requested, id_aw, target_aw, true}}
        )
        |> Conversations.update(id_aw, &Conversation.refresh_session_pid(&1, old_aw, new_aw))
        |> ProjectMove.session_restarted(id_aw, old_aw, new_aw)
        |> await_editor_move_event()

      refute_received {:project_move_event, _}
      assert {:ok, %{status: :approval_waiting}} = Conversations.fetch(aw_queued, id_aw)
      assert ProjectMove.pending_tool_moves(aw_queued)[id_aw] == target_aw

      # 3. Unrelated committed folder reconciles Conversation.project_root without falsely claiming target_path moved.
      id_u = "session-unrelated-folder-#{System.unique_integer([:positive])}"
      {:scratch, dir_u} = scratch_u = WorkingFolder.scratch(id_u)
      on_exit(fn -> File.rm_rf(dir_u) end)

      old_u = spawn_link(fn -> blocking_session_loop(parent, scratch_u, true) end)
      on_exit(fn -> send(old_u, :stop) end)

      new_u =
        start_session(
          session_id: id_u,
          provider_opts: [
            working_folder: {:project, canon_unrelated},
            project_root: canon_unrelated
          ]
        )

      target_intended = Path.join(outside_base, "intended-target")

      in_flight_u =
        aw_queued
        |> attach_session(id_u, old_u)
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, old_u, {:move_to_project_requested, id_u, target_intended, true}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_u, _}

      after_unrelated_restart =
        in_flight_u
        |> Conversations.update(id_u, &Conversation.refresh_session_pid(&1, old_u, new_u))
        |> ProjectMove.session_restarted(id_u, old_u, new_u)
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_unrelated}} =
               Conversations.fetch(after_unrelated_restart, id_u)

      assert canon_unrelated in Project.known_projects(
               after_unrelated_restart.interaction.project_server
             )

      assert after_unrelated_restart.shell_runtime.state.notice.message =~
               "interrupted when the chat session restarted"

      refute after_unrelated_restart.shell_runtime.state.notice.message =~ "Moved chat to"
    end

    test "reconciles preparing moves on restart, rejects stale preparation replies, and survives double restarts before recovery finishes",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_b: id_b
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-prepare-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Restart during start_prepare for :tool rejects stale {:prepared, ...} and retries on new_pid.
      id_t = "session-prepare-tool-#{System.unique_integer([:positive])}"
      {:scratch, dir_t} = scratch_t = WorkingFolder.scratch(id_t)
      on_exit(fn -> File.rm_rf(dir_t) end)

      old_tool_pid =
        spawn_link(fn -> blocking_session_loop(parent, scratch_t, :block_reconcile_read) end)

      on_exit(fn -> send(old_tool_pid, :stop) end)

      target_tool = Path.join(outside_base, "prepare-tool-target")

      preparing_tool =
        base_state
        |> attach_session(id_t, old_tool_pid)
        |> ConversationWorkflow.open(id_t)
        |> dispatch_editor_event(
          {:agent_event, old_tool_pid, {:move_to_project_requested, id_t, target_tool, true}}
        )

      assert_receive {:working_folder_blocked, prep_worker_t}

      assert {prep_ref_t, ^old_tool_pid, ^target_tool, :tool} =
               preparing_tool.agent_connection.preparing_project_moves[id_t]

      new_tool_pid =
        start_session(
          session_id: id_t,
          provider_opts: [working_folder: scratch_t, project_root: dir_t]
        )

      restarted_tool =
        preparing_tool
        |> Conversations.update(
          id_t,
          &Conversation.refresh_session_pid(&1, old_tool_pid, new_tool_pid)
        )
        |> ProjectMove.session_restarted(id_t, old_tool_pid, new_tool_pid)

      assert restarted_tool.agent_connection.preparing_project_moves == %{}
      assert ProjectMove.pending_tool_moves(restarted_tool) == %{id_t => target_tool}

      # Consume the restart reconcile message before delivering the stale old_pid preparation reply.
      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_t, ^new_tool_pid, _, _, _, _, _}} =
                       tool_reconcile_msg

      # Unblock old_tool_pid prepare worker after simulating it returning {:error, :no_session} or stale :ready.
      stale_prepare_msg =
        {:project_move_event,
         {:prepared, id_t, old_tool_pid, target_tool, :tool, prep_ref_t, 0, {:error, :no_session}}}

      after_stale_prepare = dispatch_editor_event(restarted_tool, stale_prepare_msg)
      refute after_stale_prepare.shell_runtime.state.notice.message

      send(old_tool_pid, :unblock_reconcile)

      assert_receive {:project_move_event,
                      {:prepared, %{session: ^old_tool_pid}, ^id_t, _, :tool, _}} =
                       real_stale_tool_prep

      after_real_stale_tool_prep =
        dispatch_editor_event(after_stale_prepare, real_stale_tool_prep)

      refute after_real_stale_tool_prep.shell_runtime.state.notice.message

      # Reconcile triggers the re-queued tool move cleanly on new_tool_pid.
      done_tool =
        after_real_stale_tool_prep
        |> dispatch_editor_event(tool_reconcile_msg)
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_tool} = Minga.Project.Root.canonical_path(target_tool)
      assert Session.working_folder(new_tool_pid) == {:project, canon_tool}
      assert {:ok, %{project_root: ^canon_tool}} = Conversations.fetch(done_tool, id_t)
      assert ProjectMove.pending_tool_moves(done_tool) == %{}

      # Also kill/cleanup prep_worker_t reference if unused.
      assert is_pid(prep_worker_t)

      # 2. Restart during start_prepare for :prompt records interruption and rejects stale reply.
      id_p = "session-prepare-prompt-#{System.unique_integer([:positive])}"
      {:scratch, dir_p} = scratch_p = WorkingFolder.scratch(id_p)
      on_exit(fn -> File.rm_rf(dir_p) end)

      old_prompt_pid =
        spawn_link(fn -> blocking_session_loop(parent, scratch_p, :block_reconcile_read) end)

      on_exit(fn -> send(old_prompt_pid, :stop) end)

      target_prompt = Path.join(outside_base, "prepare-prompt-target")

      preparing_prompt =
        done_tool
        |> attach_session(id_p, old_prompt_pid)
        |> ConversationWorkflow.open(id_p)
        |> ProjectMove.submit_target(target_prompt)

      assert_receive {:working_folder_blocked, _prep_worker_p}

      assert {prep_ref_p, ^old_prompt_pid, ^target_prompt, :prompt} =
               preparing_prompt.agent_connection.preparing_project_moves[id_p]

      new_prompt_pid =
        start_session(
          session_id: id_p,
          provider_opts: [working_folder: scratch_p, project_root: dir_p]
        )

      restarted_prompt =
        preparing_prompt
        |> Conversations.update(
          id_p,
          &Conversation.refresh_session_pid(&1, old_prompt_pid, new_prompt_pid)
        )
        |> ProjectMove.session_restarted(id_p, old_prompt_pid, new_prompt_pid)

      assert restarted_prompt.agent_connection.preparing_project_moves == %{}

      assert {:interrupted_prepare, ^prep_ref_p, ^target_prompt} =
               restarted_prompt.agent_connection.restart_pending_project_moves[id_p]

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_p, ^new_prompt_pid, _, _, _, _, _}} =
                       prompt_reconcile_msg

      # Late stale {:prepared, ...} from old_prompt_pid is ignored.
      prior_notice = restarted_prompt.shell_runtime.state.notice.message

      after_stale_prompt =
        dispatch_editor_event(
          restarted_prompt,
          {:project_move_event,
           {:prepared, id_p, old_prompt_pid, target_prompt, :prompt, prep_ref_p, 0,
            {:error, :no_session}}}
        )

      assert after_stale_prompt.shell_runtime.state.notice.message == prior_notice

      send(old_prompt_pid, :unblock_reconcile)

      assert_receive {:project_move_event,
                      {:prepared, %{session: ^old_prompt_pid}, ^id_p, _, :prompt, _}} =
                       real_stale_prompt_prep

      after_real_stale_prompt_prep =
        dispatch_editor_event(after_stale_prompt, real_stale_prompt_prep)

      assert after_real_stale_prompt_prep.shell_runtime.state.notice.message == prior_notice

      settled_prompt =
        dispatch_editor_event(after_real_stale_prompt_prep, prompt_reconcile_msg)

      assert settled_prompt.agent_connection.restart_pending_project_moves == %{}

      assert settled_prompt.shell_runtime.state.notice.message =~
               "interrupted when the chat session restarted"

      # 3. Double restart (pid_1 -> pid_2 -> pid_3) before pid_2 reconcile completes preserves recovery for pid_3.
      id_d = "session-double-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_d} = scratch_d = WorkingFolder.scratch(id_d)
      on_exit(fn -> File.rm_rf(dir_d) end)

      pid_1 = spawn_link(fn -> blocking_session_loop(parent, scratch_d, true) end)
      on_exit(fn -> send(pid_1, :stop) end)

      target_double = Path.join(outside_base, "double-restart-target")

      in_flight_d =
        settled_prompt
        |> attach_session(id_d, pid_1)
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, pid_1, {:move_to_project_requested, id_d, target_double, true}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_d, _}

      pid_2 =
        start_session(
          session_id: id_d,
          provider_opts: [working_folder: scratch_d, project_root: dir_d]
        )

      pid_3 =
        start_session(
          session_id: id_d,
          provider_opts: [working_folder: scratch_d, project_root: dir_d]
        )

      after_first_restart =
        in_flight_d
        |> Conversations.update(id_d, &Conversation.refresh_session_pid(&1, pid_1, pid_2))
        |> ProjectMove.session_restarted(id_d, pid_1, pid_2)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_d, ^pid_2, _, _, _, _, _}} =
                       stale_reconcile_2

      assert {:retired_executing, _ref_d, ^scratch_d, ^target_double, false} =
               after_first_restart.agent_connection.restart_pending_project_moves[id_d]

      after_second_restart =
        after_first_restart
        |> Conversations.update(id_d, &Conversation.refresh_session_pid(&1, pid_2, pid_3))
        |> ProjectMove.session_restarted(id_d, pid_2, pid_3)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_d, ^pid_3, _, _, _, _, _}} =
                       reconcile_3

      # Stale reconcile for pid_2 is ignored and preserves restart_pending_project_moves for pid_3.
      after_stale_2 = dispatch_editor_event(after_second_restart, stale_reconcile_2)
      assert Map.has_key?(after_stale_2.agent_connection.restart_pending_project_moves, id_d)

      # Reconcile for pid_3 finishes recovery cleanly and reports the interruption.
      settled_double = dispatch_editor_event(after_stale_2, reconcile_3)
      assert settled_double.agent_connection.restart_pending_project_moves == %{}

      assert settled_double.shell_runtime.state.notice.message =~
               "interrupted when the chat session restarted"
    end

    test "observes scratch file transfer outcomes and failures across session restart in both event orders",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_b: id_b
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-scratch-watch-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # Order A: reconcile runs while scratch transfer is still pending, then transfer fails with collision.
      id_a1 = "session-scratch-watch-a-#{System.unique_integer([:positive])}"
      {:scratch, dir_a1} = scratch_a1 = WorkingFolder.scratch(id_a1)
      File.mkdir_p!(dir_a1)
      File.write!(Path.join(dir_a1, "proto.ex"), "defmodule ProtoA1 do end")
      on_exit(fn -> File.rm_rf(dir_a1) end)

      old_a1 =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_a1, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_a1, :stop) end)

      target_a1 = Path.join(outside_base, "scratch-watch-order-a")
      File.mkdir_p!(Path.join(target_a1, ".git"))
      {:ok, canon_a1} = Minga.Project.Root.canonical_path(target_a1)

      prompted_a1 =
        base_state
        |> attach_session(id_a1, old_a1)
        |> ConversationWorkflow.open(id_a1)
        |> dispatch_editor_event(
          {:agent_event, old_a1, {:move_to_project_requested, id_a1, target_a1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a1}}} =
               prompted_a1.shell_runtime.state.modal

      in_flight_a1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a1), ctx_a1)

      {ref_a1, _epoch_a1} =
        Map.fetch!(in_flight_a1.agent_connection.project_move_requests, id_a1)

      assert {^ref_a1, ^old_a1, mon_a1, ^scratch_a1, ^target_a1, true, :executing} =
               in_flight_a1.agent_connection.in_flight_project_moves[id_a1]

      assert_receive {:change_working_folder_blocked, _worker_a1, {:project, ^canon_a1}}

      new_a1 =
        start_session(
          session_id: id_a1,
          provider_opts: [working_folder: {:project, canon_a1}, project_root: canon_a1]
        )

      restarted_a1 =
        in_flight_a1
        |> Conversations.update(id_a1, &Conversation.refresh_session_pid(&1, old_a1, new_a1))
        |> ProjectMove.session_restarted(id_a1, old_a1, new_a1)

      # Monitor remains active in scratch_transfer_watches across the restart.
      assert %{^ref_a1 => {^id_a1, ^mon_a1, ^scratch_a1, ^target_a1, :pending}} =
               restarted_a1.agent_connection.scratch_transfer_watches

      # Reconcile completes before the old scratch transfer finishes.
      reconciled_a1 = await_editor_move_event(restarted_a1)
      assert {:ok, %{project_root: ^canon_a1}} = Conversations.fetch(reconciled_a1, id_a1)

      assert reconciled_a1.shell_runtime.state.notice.message =~
               "scratch file transfer is still pending confirmation"

      # Now unblock old_a1's change_working_folder reply; finalize_scratch_after_move hits the collision.
      send(old_a1, :unblock_cwf)
      after_watch_a1 = await_editor_move_event(reconciled_a1)
      assert after_watch_a1.agent_connection.scratch_transfer_watches == %{}
      assert File.exists?(Path.join(dir_a1, "proto.ex"))

      assert after_watch_a1.shell_runtime.state.notice.message =~
               "could not move scratch files"

      assert after_watch_a1.shell_runtime.state.notice.message =~ "already exists"

      # Order B: watched scratch transfer worker is killed before restart reconcile arrives.
      id_a2 = "session-scratch-watch-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_a2} = scratch_a2 = WorkingFolder.scratch(id_a2)
      File.mkdir_p!(dir_a2)
      File.write!(Path.join(dir_a2, "proto.ex"), "defmodule ProtoA2 do end")
      on_exit(fn -> File.rm_rf(dir_a2) end)

      old_a2 = spawn_link(fn -> blocking_session_loop(parent, scratch_a2, true) end)
      on_exit(fn -> send(old_a2, :stop) end)

      target_a2 = Path.join(outside_base, "scratch-watch-order-b")
      File.mkdir_p!(Path.join(target_a2, ".git"))
      {:ok, canon_a2} = Minga.Project.Root.canonical_path(target_a2)

      prompted_a2 =
        after_watch_a1
        |> attach_session(id_a2, old_a2)
        |> ConversationWorkflow.open(id_a2)
        |> dispatch_editor_event(
          {:agent_event, old_a2, {:move_to_project_requested, id_a2, target_a2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a2}}} =
               prompted_a2.shell_runtime.state.modal

      in_flight_a2 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a2), ctx_a2)

      {ref_a2, _epoch_a2} =
        Map.fetch!(in_flight_a2.agent_connection.project_move_requests, id_a2)

      {^ref_a2, ^old_a2, mon_a2, ^scratch_a2, ^target_a2, true, :executing} =
        in_flight_a2.agent_connection.in_flight_project_moves[id_a2]

      assert_receive {:change_working_folder_blocked, worker_a2, _}

      new_a2 =
        start_session(
          session_id: id_a2,
          provider_opts: [working_folder: {:project, canon_a2}, project_root: canon_a2]
        )

      restarted_a2 =
        in_flight_a2
        |> Conversations.update(id_a2, &Conversation.refresh_session_pid(&1, old_a2, new_a2))
        |> ProjectMove.session_restarted(id_a2, old_a2, new_a2)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_a2, ^new_a2, _, _, _, _, _}} =
                       reconcile_a2_msg

      # Worker dies with :killed while reconcile is still in flight.
      Process.exit(worker_a2, :kill)
      assert_receive {:DOWN, ^mon_a2, :process, ^worker_a2, :killed} = down_a2

      {:noreply, watch_resolved_a2} = MingaEditor.handle_info(down_a2, restarted_a2)

      assert %{^ref_a2 => {^id_a2, nil, ^scratch_a2, ^target_a2, {:resolved, _, false}}} =
               watch_resolved_a2.agent_connection.scratch_transfer_watches

      # Now reconcile arrives and surfaces the resolved worker/scratch failure alongside the commit.
      settled_a2 =
        watch_resolved_a2
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(reconcile_a2_msg)

      assert settled_a2.agent_connection.scratch_transfer_watches == %{}
      assert {:ok, %{project_root: ^canon_a2}} = Conversations.fetch(settled_a2, id_a2)
      assert settled_a2.shell_runtime.state.notice.message =~ "Moved chat to"
      assert settled_a2.shell_runtime.state.notice.message =~ "move worker failed"
    end

    test "syncs active workspace to Move 1's committed project when a superseding Move 2 fails",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_a: id_a,
        session_a: session_a,
        scratch_a: scratch_a
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-sync-workspace-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      repo_old = Path.join(outside_base, "repo-old")
      target_1 = Path.join(outside_base, "move-1-committed")
      File.mkdir_p!(Path.join(repo_old, ".git"))
      File.mkdir_p!(Path.join(target_1, ".git"))
      {:ok, canon_old} = Minga.Project.Root.canonical_path(repo_old)
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, root_old} = Minga.Project.Root.directory(canon_old)
      Project.add(base_state.interaction.project_server, canon_old)
      {:ok, _snap} = Project.activate(base_state.interaction.project_server, root_old)

      # Start Move 1 while chat A is active and project_server / file_tree point to repo_old.
      in_flight_1 =
        base_state
        |> MingaEditor.FileTree.Freshness.update_project_root(canon_old)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_a)

      assert {^ref_1, ^session_a, _mon_1, ^scratch_a, ^target_1, false, :executing} =
               in_flight_1.agent_connection.in_flight_project_moves[id_a]

      assert_receive {:project_move_event,
                      {:moved, %{ref: ^ref_1, session: ^session_a}, ^id_a, ^target_1, :tool,
                       {:ok, ^canon_1, false, false}} = moved_1}

      # Superseding Move 2 ("~") queues while Move 1 is in flight and chat A remains active.
      with_queued_2 =
        dispatch_editor_event(
          in_flight_1,
          {:agent_event, session_a, {:move_to_project_requested, id_a, "~", true}}
        )

      assert ProjectMove.pending_tool_moves(with_queued_2) == %{id_a => "~"}

      # Move 1 commits canon_1 (deferred workspace activation while Move 2 drains), then Move 2 fails validation.
      after_move_2_failed =
        with_queued_2
        |> dispatch_editor_event({:project_move_event, moved_1})
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(after_move_2_failed, id_a)
      assert Project.root(after_move_2_failed.interaction.project_server) == canon_1
      assert after_move_2_failed.workspace.file_tree.project_root == canon_1
      assert after_move_2_failed.shell_runtime.state.notice.message =~ "too broad"
    end

    test "retains approval when preparation sees a dead session before restart or stop arrives",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-dead-prep-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Restart path: old_pid dies while preparing, {:error, :session_unavailable} arrives before session_restarted.
      id_r = "session-dead-prep-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_r} = scratch_r = WorkingFolder.scratch(id_r)
      on_exit(fn -> File.rm_rf(dir_r) end)

      old_r = spawn(fn -> blocking_session_loop(parent, scratch_r, :block_reconcile_read) end)
      target_r = Path.join(outside_base, "dead-prep-restart-target")

      preparing_r =
        base_state
        |> attach_session(id_r, old_r)
        |> ConversationWorkflow.open(id_r)
        |> dispatch_editor_event(
          {:agent_event, old_r, {:move_to_project_requested, id_r, target_r, true}}
        )

      assert_receive {:working_folder_blocked, _prep_worker_r}

      assert {ref_r, ^old_r, ^target_r, :tool} =
               preparing_r.agent_connection.preparing_project_moves[id_r]

      # Kill old_r so fetch_movable_folder hits catch :exit before session_restarted reaches the editor.
      Process.exit(old_r, :kill)

      assert_receive {:project_move_event,
                      {:prepared, %{session: ^old_r, ref: ^ref_r}, ^id_r, ^target_r, :tool,
                       {:error, :session_unavailable}}} = prepared_dead_msg

      after_dead_prep = dispatch_editor_event(preparing_r, prepared_dead_msg)
      refute after_dead_prep.shell_runtime.state.notice.message

      assert {^ref_r, ^old_r, ^target_r, :tool} =
               after_dead_prep.agent_connection.preparing_project_moves[id_r]

      assert after_dead_prep.agent_connection.project_move_requests[id_r] == {ref_r, 0}

      new_r =
        start_session(
          session_id: id_r,
          provider_opts: [working_folder: scratch_r, project_root: dir_r]
        )

      done_r =
        after_dead_prep
        |> Conversations.update(id_r, &Conversation.refresh_session_pid(&1, old_r, new_r))
        |> ProjectMove.session_restarted(id_r, old_r, new_r)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_r} = Minga.Project.Root.canonical_path(target_r)
      assert Session.working_folder(new_r) == {:project, canon_r}
      assert {:ok, %{project_root: ^canon_r}} = Conversations.fetch(done_r, id_r)
      assert done_r.agent_connection.preparing_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done_r) == %{}

      # 2. Stop path: old_s dies while preparing and :session_unavailable arrives before session_stopped.
      id_s = "session-dead-prep-stop-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id_s)
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, :block_reconcile_read) end)
      target_s = Path.join(outside_base, "dead-prep-stop-target")

      preparing_s =
        done_r
        |> attach_session(id_s, old_s)
        |> ConversationWorkflow.open(id_s)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id_s, target_s, true}}
        )

      assert_receive {:working_folder_blocked, _prep_worker_s}
      Process.exit(old_s, :kill)

      assert_receive {:project_move_event,
                      {:prepared, %{session: ^old_s}, ^id_s, ^target_s, :tool,
                       {:error, :session_unavailable}}} = prepared_stop_msg

      after_dead_stop_prep = dispatch_editor_event(preparing_s, prepared_stop_msg)
      stopped = ProjectMove.session_stopped(after_dead_stop_prep, id_s)

      assert stopped.agent_connection.preparing_project_moves == %{}
      assert Map.get(stopped.agent_connection.project_move_requests, id_s) == nil
      assert stopped.shell_runtime.state.notice.message =~ "the chat session ended"
    end

    test "reconciles an owned conversation across two rapid session restarts through EventDispatcher",
         %{tmp_dir: dir} do
      session_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      manager_name = :"project_move_rapid_restart_#{System.unique_integer([:positive])}"

      manager =
        start_supervised!(
          {SessionManager, name: manager_name, session_supervisor: session_supervisor}
        )

      id_a = "session-rapid-a-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      on_exit(fn -> File.rm_rf(dir_a) end)

      assert {:ok, ^id_a, pid_3} =
               SessionManager.start_session(manager,
                 session_id: id_a,
                 provider: Minga.Test.SessionMockProvider,
                 provider_opts: [working_folder: scratch_a, project_root: dir_a],
                 persist?: false,
                 hooks_enabled?: false
               )

      pid_1 = start_supervised!({Minga.Test.StubServer, []}, id: :rapid_stub_1)
      pid_2 = start_supervised!({Minga.Test.StubServer, []}, id: :rapid_stub_2)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-rapid-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      target_a = Path.join(outside_base, "rapid-restart-target")

      base =
        make_state(dir)
        |> put_in([Access.key(:agent_connection), Access.key(:session_manager)], manager)
        |> attach_session(id_a, pid_1)
        |> ConversationWorkflow.open(id_a)
        |> Conversations.update(id_a, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, pid_1, {:move_to_project_requested, id_a, target_a, true}}
        )

      event_1_to_2 = %SessionRestartedEvent{
        session_id: id_a,
        old_pid: pid_1,
        new_pid: pid_2,
        reason: :killed
      }

      event_2_to_3 = %SessionRestartedEvent{
        session_id: id_a,
        old_pid: pid_2,
        new_pid: pid_3,
        reason: :killed
      }

      # 1. Event (pid_1 -> pid_2) arrives when SessionManager already holds pid_3: reconciles straight to pid_3,
      # and the follow-up (pid_2 -> pid_3) is cleanly treated as already reconciled.
      after_ev_1 =
        EventDispatcher.dispatch(base, :agent_session_restarted, event_1_to_2, nil)

      assert {:ok, %{session: ^pid_3}} = Conversations.fetch(after_ev_1, id_a)

      after_ev_2 =
        EventDispatcher.dispatch(after_ev_1, :agent_session_restarted, event_2_to_3, nil)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      assert {:ok, %{session: ^pid_3, project_root: ^canon_a}} =
               Conversations.fetch(after_ev_2, id_a)

      assert Session.working_folder(pid_3) == {:project, canon_a}

      # 2. If (pid_1 -> pid_2) was missed/dropped while editor still holds pid_1, (pid_2 -> pid_3) reconciles to pid_3.
      id_b = "session-rapid-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)
      on_exit(fn -> File.rm_rf(dir_b) end)

      assert {:ok, ^id_b, pid_b3} =
               SessionManager.start_session(manager,
                 session_id: id_b,
                 provider: Minga.Test.SessionMockProvider,
                 provider_opts: [working_folder: scratch_b, project_root: dir_b],
                 persist?: false,
                 hooks_enabled?: false
               )

      pid_b1 = start_supervised!({Minga.Test.StubServer, []}, id: :rapid_stub_b1)
      pid_b2 = start_supervised!({Minga.Test.StubServer, []}, id: :rapid_stub_b2)
      target_b = Path.join(outside_base, "rapid-missed-target")

      missed_base =
        after_ev_2
        |> attach_session(id_b, pid_b1)
        |> Conversations.update(id_b, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, pid_b1, {:move_to_project_requested, id_b, target_b, true}}
        )

      event_b2_to_b3 = %SessionRestartedEvent{
        session_id: id_b,
        old_pid: pid_b2,
        new_pid: pid_b3,
        reason: :killed
      }

      after_missed =
        EventDispatcher.dispatch(missed_base, :agent_session_restarted, event_b2_to_b3, nil)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      assert {:ok, %{session: ^pid_b3, project_root: ^canon_b}} =
               Conversations.fetch(after_missed, id_b)

      assert Session.working_folder(pid_b3) == {:project, canon_b}
    end

    test "surfaces an earlier scratch transfer failure even when a queued replacement move succeeds",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-superseded-scratch-err-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_s = "session-superseded-scratch-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id_s)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoSuperseded do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      session_s =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_s, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(session_s, :stop) end)

      target_1 = Path.join(outside_base, "superseded-first")
      target_2 = Path.join(outside_base, "superseded-replacement")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted =
        base_state
        |> attach_session(id_s, session_s)
        |> ConversationWorkflow.open(id_s)
        |> dispatch_editor_event(
          {:agent_event, session_s, {:move_to_project_requested, id_s, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted.shell_runtime.state.modal

      in_flight_1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx_1)

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      # Superseding replacement move queues while Move 1's scratch move is still in flight.
      with_queued_2 =
        dispatch_editor_event(
          in_flight_1,
          {:agent_event, session_s, {:move_to_project_requested, id_s, target_2, true}}
        )

      assert ProjectMove.pending_tool_moves(with_queued_2) == %{id_s => target_2}

      # Unblock Move 1: it commits canon_1, hits the proto.ex collision, and delivers {:committed_with_error, ...}.
      send(session_s, :unblock_cwf)

      assert_receive {:project_move_event,
                      {:moved, %{session: ^session_s}, ^id_s, ^target_1, :tool,
                       {:error, {:collision, _}}}} = moved_1_err

      drained = dispatch_editor_event(with_queued_2, moved_1_err)
      assert drained.shell_runtime.state.notice.message =~ "Moved chat to"
      assert drained.shell_runtime.state.notice.message =~ "scratch transfer failed"

      err_card_during_drain = NotificationCenter.newest_error(drained.feedback.notifications)
      assert err_card_during_drain != nil
      assert err_card_during_drain.title =~ "scratch transfer failed"
      assert err_card_during_drain.body =~ "already exists"

      # Replacement Move 2 prepares and succeeds cleanly to canon_2, while preserving the earlier scratch error card.
      done =
        drained
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Session.working_folder(session_s) == {:project, canon_2}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done, id_s)
      assert canon_1 in Project.known_projects(done.interaction.project_server)
      assert File.exists?(Path.join(dir_s, "proto.ex"))

      err_card_after_success = NotificationCenter.newest_error(done.feedback.notifications)
      assert err_card_after_success != nil
      assert err_card_after_success.title =~ "Moved chat to"
      assert err_card_after_success.title =~ "scratch transfer failed"
      assert err_card_after_success.body =~ "already exists"
    end

    test "finishes move immediately on working_folder timeout or nil folder instead of waiting for stop/restart",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        id_a: id_a,
        session_a: session_a
      } = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-timeout-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      # 1. Preparation timeout on a live session clears preparing state and notifies immediately.
      parent = self()

      {:scratch, dir_t} =
        scratch_t = WorkingFolder.scratch("timeout-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(dir_t) end)

      id_t = "session-prep-timeout-#{System.unique_integer([:positive])}"
      target_t = Path.join(outside_base, "timeout-target")

      timeout_pid =
        spawn_link(fn -> blocking_session_loop(parent, scratch_t, :block_reconcile_read) end)

      on_exit(fn -> send(timeout_pid, :stop) end)

      preparing_t =
        base_state
        |> attach_session(id_t, timeout_pid)
        |> ConversationWorkflow.open(id_t)
        |> dispatch_editor_event(
          {:agent_event, timeout_pid, {:move_to_project_requested, id_t, target_t, true}}
        )

      assert_receive {:working_folder_blocked, _prep_worker_t}

      assert {ref_t, ^timeout_pid, ^target_t, :tool} =
               preparing_t.agent_connection.preparing_project_moves[id_t]

      after_timeout =
        dispatch_editor_event(
          preparing_t,
          {:project_move_event,
           {:prepared, id_t, timeout_pid, target_t, :tool, ref_t, 0, {:error, :session_timeout}}}
        )

      assert after_timeout.agent_connection.preparing_project_moves == %{}
      assert Map.get(after_timeout.agent_connection.project_move_requests, id_t) == nil
      assert after_timeout.shell_runtime.state.notice.message =~ "timed out"
      send(timeout_pid, :unblock_reconcile)
      assert_receive {:project_move_event, {:prepared, _, ^id_t, _, :tool, _}}

      # 2. Live session returning nil for working_folder clears preparing state with :no_session immediately.
      id_n = "session-prep-nil-#{System.unique_integer([:positive])}"
      target_n = Path.join(outside_base, "nil-folder-target")
      nil_pid = spawn_link(fn -> blocking_session_loop(parent, nil, false) end)
      on_exit(fn -> send(nil_pid, :stop) end)

      after_nil_prep =
        after_timeout
        |> attach_session(id_n, nil_pid)
        |> ConversationWorkflow.open(id_n)
        |> dispatch_editor_event(
          {:agent_event, nil_pid, {:move_to_project_requested, id_n, target_n, true}}
        )
        |> await_editor_move_event()

      assert after_nil_prep.agent_connection.preparing_project_moves == %{}
      assert Map.get(after_nil_prep.agent_connection.project_move_requests, id_n) == nil
      assert after_nil_prep.shell_runtime.state.notice.message =~ "Open a local agent chat"

      # Existing live session remains movable afterward.
      assert is_pid(session_a)
      assert {:ok, _} = Conversations.fetch(after_nil_prep, id_a)
    end

    test "clears and reports a pending move when a dropped restart is followed by terminal stop for that replacement",
         %{tmp_dir: dir} do
      session_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      manager_name = :"project_move_dropped_restart_#{System.unique_integer([:positive])}"

      manager =
        start_supervised!(
          {SessionManager, name: manager_name, session_supervisor: session_supervisor}
        )

      id = "session-dropped-restart-#{System.unique_integer([:positive])}"
      pid_1 = start_supervised!({Minga.Test.StubServer, []}, id: :dropped_stub_1)
      pid_2 = start_supervised!({Minga.Test.StubServer, []}, id: :dropped_stub_2)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-dropped-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      target = Path.join(outside_base, "dropped-restart-target")

      base =
        make_state(dir)
        |> put_in([Access.key(:agent_connection), Access.key(:session_manager)], manager)
        |> attach_session(id, pid_1)
        |> ConversationWorkflow.open(id)
        |> Conversations.update(id, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, pid_1, {:move_to_project_requested, id, target, true}}
        )

      # 1. Restart arrives when SessionManager no longer holds a live pid_2 (pid_2 crashed before attachment).
      restarted_event = %SessionRestartedEvent{
        session_id: id,
        old_pid: pid_1,
        new_pid: pid_2,
        reason: :killed
      }

      after_dropped_restart =
        EventDispatcher.dispatch(base, :agent_session_restarted, restarted_event, nil)

      assert pid_2 in after_dropped_restart.agent_connection.unattached_restart_pids[id]
      assert ProjectMove.pending_tool_moves(after_dropped_restart) == %{id => target}

      # 2. Terminal stop for pid_2 still matches the conversation via unattached_restart_pids and clears the move.
      stopped_event = %SessionStoppedEvent{
        session_id: id,
        pid: pid_2,
        reason: {:restart_exhausted, :killed}
      }

      after_terminal_stop =
        EventDispatcher.dispatch(
          after_dropped_restart,
          :agent_session_stopped,
          stopped_event,
          nil
        )

      assert {:ok, %{session: nil, status: :error}} = Conversations.fetch(after_terminal_stop, id)
      assert after_terminal_stop.agent_connection.unattached_restart_pids == %{}
      assert ProjectMove.pending_tool_moves(after_terminal_stop) == %{}
      assert Map.get(after_terminal_stop.agent_connection.project_move_requests, id) == nil
      assert after_terminal_stop.shell_runtime.state.notice.message =~ "the chat session ended"
    end

    test "retains a persistent failure card for a watched scratch failure when a replacement succeeds after restart",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-restart-scratch-err-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_w = "session-restart-replacement-watch-#{System.unique_integer([:positive])}"
      {:scratch, dir_w} = scratch_w = WorkingFolder.scratch(id_w)
      File.mkdir_p!(dir_w)
      File.write!(Path.join(dir_w, "proto.ex"), "defmodule ProtoWatchReplace do end")
      on_exit(fn -> File.rm_rf(dir_w) end)

      old_w =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_w, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_w, :stop) end)

      target_1 = Path.join(outside_base, "restart-watch-first")
      target_2 = Path.join(outside_base, "restart-watch-replacement")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted =
        base_state
        |> attach_session(id_w, old_w)
        |> ConversationWorkflow.open(id_w)
        |> dispatch_editor_event(
          {:agent_event, old_w, {:move_to_project_requested, id_w, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted.shell_runtime.state.modal

      in_flight_1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx_1)

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      # Queue replacement move_2, then restart old_w -> new_w while Move 1's scratch transfer is in flight.
      queued =
        dispatch_editor_event(
          in_flight_1,
          {:agent_event, old_w, {:move_to_project_requested, id_w, target_2, true}}
        )

      new_w =
        start_session(
          session_id: id_w,
          provider_opts: [working_folder: {:project, canon_1}, project_root: canon_1]
        )

      restarted =
        queued
        |> Conversations.update(id_w, &Conversation.refresh_session_pid(&1, old_w, new_w))
        |> ProjectMove.session_restarted(id_w, old_w, new_w)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_w, ^new_w, _, _, _, _, _}} =
                       reconcile_msg

      # Old worker hits the proto.ex collision before reconcile arrives.
      send(old_w, :unblock_cwf)
      watch_resolved = await_editor_move_event(restarted)

      # Reconcile surfaces the watched scratch failure persistently and drains replacement target_2 to success.
      done =
        watch_resolved
        |> dispatch_editor_event(reconcile_msg)
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Session.working_folder(new_w) == {:project, canon_2}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done, id_w)
      assert canon_1 in Project.known_projects(done.interaction.project_server)
      assert File.exists?(Path.join(dir_w, "proto.ex"))
      assert done.shell_runtime.state.notice.message =~ "Moved chat to"

      assert [err_card] = done.feedback.notifications.items
      assert err_card.repeat_count == 1
      assert err_card.title =~ "Moved chat to"
      assert err_card.title =~ "could not move scratch files"
      assert err_card.body =~ "already exists"
    end

    test "retains a persistent failure card for an earlier watched scratch failure even if a new approval arrives before reconciliation",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-new-approval-err-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_n = "session-new-approval-after-err-#{System.unique_integer([:positive])}"
      {:scratch, dir_n} = scratch_n = WorkingFolder.scratch(id_n)
      File.mkdir_p!(dir_n)
      File.write!(Path.join(dir_n, "proto.ex"), "defmodule ProtoNewApproval do end")
      on_exit(fn -> File.rm_rf(dir_n) end)

      old_n =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_n, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_n, :stop) end)

      target_1 = Path.join(outside_base, "new-approval-first")
      target_2 = Path.join(outside_base, "new-approval-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted =
        base_state
        |> attach_session(id_n, old_n)
        |> ConversationWorkflow.open(id_n)
        |> dispatch_editor_event(
          {:agent_event, old_n, {:move_to_project_requested, id_n, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted.shell_runtime.state.modal

      in_flight_1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx_1)

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      new_n =
        start_session(
          session_id: id_n,
          provider_opts: [working_folder: {:project, canon_1}, project_root: canon_1]
        )

      restarted =
        in_flight_1
        |> Conversations.update(id_n, &Conversation.refresh_session_pid(&1, old_n, new_n))
        |> ProjectMove.session_restarted(id_n, old_n, new_n)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_n, ^new_n, _, _, _, _, _}} =
                       reconcile_msg

      # Old scratch transfer fails BEFORE reconcile arrives, then a brand-new approval arrives BEFORE reconcile!
      send(old_n, :unblock_cwf)
      after_watch_failure = await_editor_move_event(restarted)

      # New approval supersedes restart_pending_project_moves and starts Move 2.
      after_new_approval =
        dispatch_editor_event(
          after_watch_failure,
          {:agent_event, new_n, {:move_to_project_requested, id_n, target_2, true}}
        )

      # Reconcile arrives afterward, and Move 2 finishes cleanly to canon_2.
      done =
        after_new_approval
        |> dispatch_editor_event(reconcile_msg)
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert done.agent_connection.scratch_transfer_watches == %{}
      assert Session.working_folder(new_n) == {:project, canon_2}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done, id_n)
      assert File.exists?(Path.join(dir_n, "proto.ex"))

      assert [err_card] = done.feedback.notifications.items
      assert err_card.repeat_count == 1
      assert err_card.title =~ "could not move scratch files"
      assert err_card.body =~ "already exists"
    end

    test "reports stopped executing move and still observes late worker outcome after terminal stop following scratch acceptance",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-terminal-stop-exec-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Terminal stop while scratch move is executing reports the target and observes late confirmation.
      id_1 = "session-stop-exec-ok-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoStopOk do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      sess_1 = spawn_link(fn -> blocking_session_loop(parent, scratch_1, :block_cwf_success) end)
      on_exit(fn -> send(sess_1, :stop) end)

      target_1 = Path.join(outside_base, "stop-exec-confirmed")
      File.mkdir_p!(Path.join(target_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)

      prompted_1 =
        base_state
        |> attach_session(id_1, sess_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, sess_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      stopped_event_1 = %SessionStoppedEvent{
        session_id: id_1,
        pid: sess_1,
        reason: {:restart_exhausted, :killed}
      }

      after_stop_1 =
        EventDispatcher.dispatch(in_flight_1, :agent_session_stopped, stopped_event_1, nil)

      assert {:ok, %{session: nil, status: :error}} = Conversations.fetch(after_stop_1, id_1)
      assert after_stop_1.shell_runtime.state.notice.message =~ Project.collapse_home(target_1)
      assert after_stop_1.shell_runtime.state.notice.message =~ "the chat session ended"
      assert map_size(after_stop_1.agent_connection.scratch_transfer_watches) == 1

      # Unblock worker: late {:moved, ...} confirms the move and transfers scratch files.
      send(sess_1, :unblock_cwf)
      confirmed = await_editor_move_event(after_stop_1)

      assert confirmed.agent_connection.scratch_transfer_watches == %{}
      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(confirmed, id_1)
      assert canon_1 in Project.known_projects(confirmed.interaction.project_server)
      assert File.exists?(Path.join(canon_1, "proto.ex"))
      assert confirmed.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"
      assert confirmed.shell_runtime.state.notice.message =~ Project.collapse_home(canon_1)

      # 2. Terminal stop followed by worker :kill surfaces a persistent scratch failure card.
      id_2 = "session-stop-exec-kill-#{System.unique_integer([:positive])}"
      {:scratch, dir_2} = scratch_2 = WorkingFolder.scratch(id_2)
      File.mkdir_p!(dir_2)
      File.write!(Path.join(dir_2, "proto.ex"), "defmodule ProtoStopKill do end")
      on_exit(fn -> File.rm_rf(dir_2) end)

      sess_2 = spawn_link(fn -> blocking_session_loop(parent, scratch_2, :block_cwf_success) end)
      on_exit(fn -> send(sess_2, :stop) end)

      target_2 = Path.join(outside_base, "stop-exec-killed")
      File.mkdir_p!(Path.join(target_2, ".git"))

      prompted_2 =
        confirmed
        |> attach_session(id_2, sess_2)
        |> ConversationWorkflow.open(id_2)
        |> dispatch_editor_event(
          {:agent_event, sess_2, {:move_to_project_requested, id_2, target_2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)

      assert_receive {:change_working_folder_blocked, worker_2, _}

      stopped_event_2 = %SessionStoppedEvent{
        session_id: id_2,
        pid: sess_2,
        reason: {:restart_exhausted, :killed}
      }

      after_stop_2 =
        EventDispatcher.dispatch(in_flight_2, :agent_session_stopped, stopped_event_2, nil)

      [{_ref_2, {^id_2, mon_2, ^scratch_2, ^target_2, :pending}}] =
        Map.to_list(after_stop_2.agent_connection.scratch_transfer_watches)

      Process.exit(worker_2, :kill)
      assert_receive {:DOWN, ^mon_2, :process, ^worker_2, :killed} = down_2

      {:noreply, after_worker_kill} = MingaEditor.handle_info(down_2, after_stop_2)
      assert after_worker_kill.agent_connection.scratch_transfer_watches == %{}
      assert File.exists?(Path.join(dir_2, "proto.ex"))
      assert after_worker_kill.shell_runtime.state.notice.message =~ "did not complete"

      err_card = NotificationCenter.newest_error(after_worker_kill.feedback.notifications)
      assert err_card != nil
      assert err_card.title =~ "Scratch file transfer for"
      assert err_card.body =~ "move worker failed"
    end

    test "retains and reconciles execution outcome when worker reports session exit before restart event arrives",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-exit-before-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Restart path: old_pid persists destination and exits while worker is calling CWF;
      # worker delivers {:moved, ..., {:error, {:session_exited, :killed}}} BEFORE session_restarted.
      id_r = "session-exit-before-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_r} = scratch_r = WorkingFolder.scratch(id_r)
      on_exit(fn -> File.rm_rf(dir_r) end)

      old_r = spawn(fn -> blocking_session_loop(parent, scratch_r, true) end)
      target_r = Path.join(outside_base, "exit-before-restart-persisted")
      File.mkdir_p!(Path.join(target_r, ".git"))
      {:ok, canon_r} = Minga.Project.Root.canonical_path(target_r)

      in_flight_r =
        base_state
        |> attach_session(id_r, old_r)
        |> ConversationWorkflow.open(id_r)
        |> dispatch_editor_event(
          {:agent_event, old_r, {:move_to_project_requested, id_r, target_r, true}}
        )
        |> await_editor_move_event()

      {ref_r, _epoch_r} = Map.fetch!(in_flight_r.agent_connection.project_move_requests, id_r)
      assert_receive {:change_working_folder_blocked, _worker_r, {:project, ^canon_r}}

      # Kill old_r so call_change_working_folder hits :exit -> {:error, {:session_exited, :killed}}.
      Process.exit(old_r, :kill)

      assert_receive {:project_move_event,
                      {:moved, %{ref: ^ref_r, session: ^old_r}, ^id_r, ^target_r, :tool,
                       {:error, {:uncertain_commit, {:killed, _}}}}} = moved_exited_msg

      after_exit_reply = dispatch_editor_event(in_flight_r, moved_exited_msg)
      assert after_exit_reply.agent_connection.in_flight_project_moves == %{}

      assert {:retired_executing, ^ref_r, ^scratch_r, ^target_r, false} =
               after_exit_reply.agent_connection.restart_pending_project_moves[id_r]

      assert {:ok, %{project_root: nil}} = Conversations.fetch(after_exit_reply, id_r)

      # Replacement session reloads the persisted destination from SessionStore.
      new_r =
        start_session(
          session_id: id_r,
          provider_opts: [working_folder: {:project, canon_r}, project_root: canon_r]
        )

      reconciled =
        after_exit_reply
        |> Conversations.update(id_r, &Conversation.refresh_session_pid(&1, old_r, new_r))
        |> ProjectMove.session_restarted(id_r, old_r, new_r)
        |> await_editor_move_event()

      assert reconciled.agent_connection.restart_pending_project_moves == %{}
      assert {:ok, %{project_root: ^canon_r}} = Conversations.fetch(reconciled, id_r)
      assert Project.root(reconciled.interaction.project_server) == canon_r
      assert reconciled.workspace.file_tree.project_root == canon_r
      assert reconciled.shell_runtime.state.notice.message =~ "Moved chat to"

      # 2. Stop path: if session_stopped arrives instead of session_restarted after {:session_exited, _},
      # the retained move clears cleanly and notifies the user.
      id_s = "session-exit-before-stop-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id_s)
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)
      target_s = Path.join(outside_base, "exit-before-stop-target")

      in_flight_s =
        reconciled
        |> attach_session(id_s, old_s)
        |> ConversationWorkflow.open(id_s)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id_s, target_s, true}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_s, _}
      Process.exit(old_s, :kill)
      after_exit_stop_reply = await_editor_move_event(in_flight_s)

      assert {:retired_executing, _, ^scratch_s, ^target_s, false} =
               after_exit_stop_reply.agent_connection.restart_pending_project_moves[id_s]

      after_stop = ProjectMove.session_stopped(after_exit_stop_reply, id_s)
      assert after_stop.agent_connection.restart_pending_project_moves == %{}
      assert after_stop.shell_runtime.state.notice.message =~ "the chat session ended"

      # 3. Scratch transfer Yes + early exit with persisted folder: reports unmoved scratch files
      # both directly and persistently even when a queued replacement move succeeds.
      id_y = "session-exit-scratch-yes-#{System.unique_integer([:positive])}"
      {:scratch, dir_y} = scratch_y = WorkingFolder.scratch(id_y)
      File.mkdir_p!(dir_y)
      File.write!(Path.join(dir_y, "proto.ex"), "defmodule ProtoExitYes do end")
      on_exit(fn -> File.rm_rf(dir_y) end)

      old_y = spawn(fn -> blocking_session_loop(parent, scratch_y, true) end)
      target_y1 = Path.join(outside_base, "exit-yes-persisted")
      target_y2 = Path.join(outside_base, "exit-yes-replacement")
      File.mkdir_p!(Path.join(target_y1, ".git"))
      File.mkdir_p!(Path.join(target_y2, ".git"))
      {:ok, canon_y1} = Minga.Project.Root.canonical_path(target_y1)
      {:ok, canon_y2} = Minga.Project.Root.canonical_path(target_y2)

      prompted_y =
        reconciled
        |> attach_session(id_y, old_y)
        |> ConversationWorkflow.open(id_y)
        |> dispatch_editor_event(
          {:agent_event, old_y, {:move_to_project_requested, id_y, target_y1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_y}}} =
               prompted_y.shell_runtime.state.modal

      in_flight_y =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_y), ctx_y)

      assert_receive {:change_working_folder_blocked, _worker_y, {:project, ^canon_y1}}

      # Queue a superseding replacement move, then kill old_y so CWF exits before scratch transfer runs.
      queued_y =
        dispatch_editor_event(
          in_flight_y,
          {:agent_event, old_y, {:move_to_project_requested, id_y, target_y2, true}}
        )

      Process.exit(old_y, :kill)
      after_exit_y = await_editor_move_event(queued_y)

      assert {:retired_executing, _, ^scratch_y, ^target_y1, true} =
               after_exit_y.agent_connection.restart_pending_project_moves[id_y]

      new_y =
        start_session(
          session_id: id_y,
          provider_opts: [working_folder: {:project, canon_y1}, project_root: canon_y1]
        )

      done_y =
        after_exit_y
        |> Conversations.update(id_y, &Conversation.refresh_session_pid(&1, old_y, new_y))
        |> ProjectMove.session_restarted(id_y, old_y, new_y)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Session.working_folder(new_y) == {:project, canon_y2}
      assert {:ok, %{project_root: ^canon_y2}} = Conversations.fetch(done_y, id_y)
      assert File.exists?(Path.join(dir_y, "proto.ex"))
      assert [err_card] = done_y.feedback.notifications.items
      assert err_card.repeat_count == 1
      assert err_card.title =~ "Moved chat to"
      assert err_card.title =~ "scratch files were not moved"

      # 4. Scratch transfer Yes + early exit with persisted folder and no queued replacement.
      id_y2 = "session-exit-scratch-yes-solo-#{System.unique_integer([:positive])}"
      {:scratch, dir_y2} = scratch_y2 = WorkingFolder.scratch(id_y2)
      File.mkdir_p!(dir_y2)
      File.write!(Path.join(dir_y2, "proto.ex"), "defmodule ProtoExitSolo do end")
      on_exit(fn -> File.rm_rf(dir_y2) end)

      old_y2 = spawn(fn -> blocking_session_loop(parent, scratch_y2, true) end)
      target_solo = Path.join(outside_base, "exit-yes-solo-persisted")
      File.mkdir_p!(Path.join(target_solo, ".git"))
      {:ok, canon_solo} = Minga.Project.Root.canonical_path(target_solo)

      prompted_y2 =
        %{
          done_y
          | feedback: %{done_y.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_y2, old_y2)
        |> ConversationWorkflow.open(id_y2)
        |> dispatch_editor_event(
          {:agent_event, old_y2, {:move_to_project_requested, id_y2, target_solo, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_y2}}} =
               prompted_y2.shell_runtime.state.modal

      in_flight_y2 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_y2), ctx_y2)

      assert_receive {:change_working_folder_blocked, _worker_y2, {:project, ^canon_solo}}
      Process.exit(old_y2, :kill)
      after_exit_y2 = await_editor_move_event(in_flight_y2)

      new_y2 =
        start_session(
          session_id: id_y2,
          provider_opts: [working_folder: {:project, canon_solo}, project_root: canon_solo]
        )

      reconciled_solo =
        after_exit_y2
        |> Conversations.update(id_y2, &Conversation.refresh_session_pid(&1, old_y2, new_y2))
        |> ProjectMove.session_restarted(id_y2, old_y2, new_y2)
        |> await_editor_move_event()

      assert File.exists?(Path.join(dir_y2, "proto.ex"))
      assert reconciled_solo.shell_runtime.state.notice.message =~ "Moved chat to"
      assert reconciled_solo.shell_runtime.state.notice.message =~ "scratch files were not moved"
      assert [solo_card] = reconciled_solo.feedback.notifications.items
      assert solo_card.repeat_count == 1
      assert solo_card.title =~ "scratch files were not moved"
    end

    test "reports which hidden scratch confirmation was superseded when a background chat gets a newer approval",
         %{tmp_dir: dir} do
      %{
        state: state,
        id_a: id_a,
        id_b: id_b,
        session_a: session_a
      } =
        setup_two_scratch_conversations(dir, files_a: [{"proto.ex", "defmodule ProtoBg do end"}])

      target_1 = Path.join(dir, "bg-hidden-first")
      target_2 = Path.join(dir, "bg-hidden-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))

      # Switch away to chat B, then send two move approvals for chat A while A remains in the background.
      with_hidden_confirm =
        state
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, false}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(with_hidden_confirm), id_a)
      assert with_hidden_confirm.shell_runtime.state.modal == :none

      superseded =
        with_hidden_confirm
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :thinking}})
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_2, false}}
        )

      assert ProjectMove.pending_scratch_confirmations(superseded) == %{}
      assert ProjectMove.pending_tool_moves(superseded) == %{id_a => target_2}
      assert superseded.shell_runtime.state.notice.message =~ "Superseded"
      assert superseded.shell_runtime.state.notice.message =~ Project.collapse_home(target_1)

      # Returning to A does not show target_1; once A settles, target_2 prompts cleanly.
      returned_and_settled =
        superseded
        |> ConversationWorkflow.open(id_a)
        |> then(fn current ->
          assert current.shell_runtime.state.modal == :none
          current
        end)
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               returned_and_settled.shell_runtime.state.modal

      assert elem(ctx_2.pending.target, 1) == target_2
    end

    test "reports unmoved scratch files when a new approval or folder update arrives before early-exit restart reconciliation",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-early-exit-new-approval-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. A new approval arrives BEFORE held {:session_restarted_reconciled, ...} after early exit.
      id_1 = "session-early-exit-new-approval-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoEarlyNewApproval do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, true) end)
      target_1 = Path.join(outside_base, "early-exit-first")
      target_2 = Path.join(outside_base, "early-exit-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted_1 =
        base_state
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}
      Process.exit(old_1, :kill)
      after_exit_1 = await_editor_move_event(in_flight_1)

      assert {_ref_exit_1, ^target_1, :unmoved} =
               after_exit_1.agent_connection.early_exit_scratch_checks[id_1]

      new_1 =
        start_session(
          session_id: id_1,
          provider_opts: [working_folder: {:project, canon_1}, project_root: canon_1]
        )

      restarted_1 =
        after_exit_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_1, ^new_1, _, _, _, _, _}} =
                       reconcile_1

      # New approval arrives BEFORE reconcile_1 is delivered (clearing restart_pending_project_moves).
      after_new_approval =
        dispatch_editor_event(
          restarted_1,
          {:agent_event, new_1, {:move_to_project_requested, id_1, target_2, true}}
        )

      # Reconcile arrives afterward: reports unmoved scratch from target_1 and target_2 completes.
      done_1 =
        after_new_approval
        |> dispatch_editor_event(reconcile_1)
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert done_1.agent_connection.early_exit_scratch_checks == %{}
      assert File.exists?(Path.join(dir_1, "proto.ex"))
      assert Session.working_folder(new_1) == {:project, canon_2}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done_1, id_1)
      assert [err_card_1] = done_1.feedback.notifications.items
      assert err_card_1.repeat_count == 1
      assert err_card_1.title =~ "Moved chat to"
      assert err_card_1.title =~ "scratch files were not moved"

      # 2. A newer :working_folder_changed arrives before held reconcile (folder_fresh? == false).
      id_2 = "session-early-exit-folder-event-#{System.unique_integer([:positive])}"
      {:scratch, dir_2} = scratch_2 = WorkingFolder.scratch(id_2)
      File.mkdir_p!(dir_2)
      File.write!(Path.join(dir_2, "proto.ex"), "defmodule ProtoEarlyFolder do end")
      on_exit(fn -> File.rm_rf(dir_2) end)

      old_2 = spawn(fn -> blocking_session_loop(parent, scratch_2, true) end)
      target_f = Path.join(outside_base, "early-exit-folder-first")
      File.mkdir_p!(Path.join(target_f, ".git"))
      {:ok, canon_f} = Minga.Project.Root.canonical_path(target_f)

      prompted_2 =
        %{
          done_1
          | feedback: %{done_1.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> dispatch_editor_event(
          {:agent_event, old_2, {:move_to_project_requested, id_2, target_f, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)

      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_f}}
      Process.exit(old_2, :kill)
      after_exit_2 = await_editor_move_event(in_flight_2)

      new_2 =
        start_session(
          session_id: id_2,
          provider_opts: [working_folder: {:project, canon_f}, project_root: canon_f]
        )

      restarted_2 =
        after_exit_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_2, ^new_2, _, _, _, _, _}} =
                       reconcile_2

      after_folder_event =
        dispatch_editor_event(
          restarted_2,
          {:agent_event, new_2, {:working_folder_changed, id_2, {:project, canon_f}}}
        )

      # Reconcile arrives afterward with folder_fresh? == false: reports once without duplication.
      done_2 = dispatch_editor_event(after_folder_event, reconcile_2)
      assert done_2.agent_connection.early_exit_scratch_checks == %{}
      assert File.exists?(Path.join(dir_2, "proto.ex"))
      assert done_2.shell_runtime.state.notice.message =~ "scratch files were not moved"
      assert [err_card_2] = done_2.feedback.notifications.items
      assert err_card_2.repeat_count == 1
      assert err_card_2.title =~ "scratch files were not moved"

      # 3. Same-target retry after an uncommitted early exit does not trigger a false failure card.
      id_3 = "session-early-exit-same-target-#{System.unique_integer([:positive])}"
      {:scratch, dir_3} = scratch_3 = WorkingFolder.scratch(id_3)
      File.mkdir_p!(dir_3)
      File.write!(Path.join(dir_3, "proto.ex"), "defmodule ProtoSameTargetRetry do end")
      on_exit(fn -> File.rm_rf(dir_3) end)

      old_3 = spawn(fn -> blocking_session_loop(parent, scratch_3, true) end)
      target_same = Path.join(outside_base, "early-exit-same-target")
      File.mkdir_p!(Path.join(target_same, ".git"))
      {:ok, canon_same} = Minga.Project.Root.canonical_path(target_same)

      prompted_3 =
        %{
          done_2
          | feedback: %{done_2.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> dispatch_editor_event(
          {:agent_event, old_3, {:move_to_project_requested, id_3, target_same, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      in_flight_3 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)

      assert_receive {:change_working_folder_blocked, _worker_3, {:project, ^canon_same}}
      Process.exit(old_3, :kill)
      after_exit_3 = await_editor_move_event(in_flight_3)

      # Replacement session restarts still in Scratch (old_3 exited before persisting).
      new_3 =
        start_session(
          session_id: id_3,
          provider_opts: [working_folder: scratch_3, project_root: dir_3]
        )

      restarted_3 =
        after_exit_3
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, new_3))
        |> ProjectMove.session_restarted(id_3, old_3, new_3)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_3, ^new_3, _, _, _, _, _}} =
                       reconcile_3

      # User retries the SAME target_same and accepts scratch transfer before reconcile_3 arrives.
      retry_prompted =
        restarted_3
        |> dispatch_editor_event(
          {:agent_event, new_3, {:move_to_project_requested, id_3, target_same, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: retry_ctx}}} =
               retry_prompted.shell_runtime.state.modal

      retry_in_flight =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(retry_prompted), retry_ctx)

      # Even if :working_folder_changed arrives while Move 2 is in flight, no false card fires!
      during_move_2 =
        dispatch_editor_event(
          retry_in_flight,
          {:agent_event, new_3, {:working_folder_changed, id_3, {:project, canon_same}}}
        )

      done_3 =
        during_move_2
        |> await_editor_move_event()
        |> dispatch_editor_event(reconcile_3)

      assert done_3.agent_connection.early_exit_scratch_checks == %{}
      assert done_3.feedback.notifications.items == []
      assert File.exists?(Path.join(canon_same, "proto.ex"))

      # 4. Move 2 committing a DIFFERENT target_d2 before reconcile_4 arrives keeps Move 1's check intact.
      id_4 = "session-early-exit-diff-target-#{System.unique_integer([:positive])}"
      {:scratch, dir_4} = scratch_4 = WorkingFolder.scratch(id_4)
      File.mkdir_p!(dir_4)
      File.write!(Path.join(dir_4, "proto.ex"), "defmodule ProtoDiffTarget do end")
      on_exit(fn -> File.rm_rf(dir_4) end)

      old_4 = spawn(fn -> blocking_session_loop(parent, scratch_4, true) end)
      target_d1 = Path.join(outside_base, "early-exit-diff-first")
      target_d2 = Path.join(outside_base, "early-exit-diff-second")
      File.mkdir_p!(Path.join(target_d1, ".git"))
      File.mkdir_p!(Path.join(target_d2, ".git"))
      {:ok, canon_d1} = Minga.Project.Root.canonical_path(target_d1)
      {:ok, canon_d2} = Minga.Project.Root.canonical_path(target_d2)

      prompted_4 =
        %{
          done_3
          | feedback: %{done_3.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_4, old_4)
        |> ConversationWorkflow.open(id_4)
        |> dispatch_editor_event(
          {:agent_event, old_4, {:move_to_project_requested, id_4, target_d1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_4}}} =
               prompted_4.shell_runtime.state.modal

      in_flight_4 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_4), ctx_4)

      assert_receive {:change_working_folder_blocked, _worker_4, {:project, ^canon_d1}}
      Process.exit(old_4, :kill)
      after_exit_4 = await_editor_move_event(in_flight_4)

      new_4 =
        start_session(
          session_id: id_4,
          provider_opts: [working_folder: {:project, canon_d1}, project_root: canon_d1]
        )

      restarted_4 =
        after_exit_4
        |> Conversations.update(id_4, &Conversation.refresh_session_pid(&1, old_4, new_4))
        |> ProjectMove.session_restarted(id_4, old_4, new_4)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_4, ^new_4, _, _, _, _, _}} =
                       reconcile_4

      # Move 2 commits canon_d2 (different target from target_d1) BEFORE reconcile_4 arrives!
      move_2_done =
        restarted_4
        |> dispatch_editor_event(
          {:agent_event, new_4, {:move_to_project_requested, id_4, target_d2, true}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Session.working_folder(new_4) == {:project, canon_d2}
      # Move 1's early-exit check must NOT have been deleted by Move 2 committing target_d2!
      assert {_ref_4, ^target_d1, :unmoved} =
               move_2_done.agent_connection.early_exit_scratch_checks[id_4]

      # Held reconcile_4 (carrying committed canon_d1) now arrives and reports Move 1's unmoved scratch!
      done_4 = dispatch_editor_event(move_2_done, reconcile_4)
      assert done_4.agent_connection.early_exit_scratch_checks == %{}
      assert File.exists?(Path.join(dir_4, "proto.ex"))
      assert [err_card_4] = done_4.feedback.notifications.items
      assert err_card_4.repeat_count == 1
      assert err_card_4.title =~ Project.collapse_home(canon_d1)
      assert err_card_4.title =~ "scratch files were not moved"
      assert err_card_4.title =~ "chat remains in #{Project.collapse_home(canon_d2)}"
      refute err_card_4.title =~ "Moved chat"
    end

    test "retains accepted scratch transfer intent across a worker crash and second restart before crash-reconcile completes",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-crash-reconcile-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_c = "session-crash-reconcile-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_c} = scratch_c = WorkingFolder.scratch(id_c)
      File.mkdir_p!(dir_c)
      File.write!(Path.join(dir_c, "proto.ex"), "defmodule ProtoCrashRestart do end")
      on_exit(fn -> File.rm_rf(dir_c) end)

      old_c = spawn_link(fn -> blocking_session_loop(parent, scratch_c, :block_reconcile) end)
      on_exit(fn -> send(old_c, :stop) end)

      target_c = Path.join(outside_base, "crash-reconcile-persisted")
      File.mkdir_p!(Path.join(target_c, ".git"))
      {:ok, canon_c} = Minga.Project.Root.canonical_path(target_c)

      prompted =
        base_state
        |> attach_session(id_c, old_c)
        |> ConversationWorkflow.open(id_c)
        |> dispatch_editor_event(
          {:agent_event, old_c, {:move_to_project_requested, id_c, target_c, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_c}}} =
               prompted.shell_runtime.state.modal

      in_flight =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx_c)

      {ref_c, _epoch_c} = Map.fetch!(in_flight.agent_connection.project_move_requests, id_c)

      assert {^ref_c, ^old_c, mon_worker, ^scratch_c, ^target_c, true, :executing} =
               in_flight.agent_connection.in_flight_project_moves[id_c]

      assert_receive {:change_working_folder_blocked, worker_pid, {:project, ^canon_c}}
      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, ^mon_worker, :process, ^worker_pid, :killed} = down_worker

      {:noreply, crash_reconciling} = MingaEditor.handle_info(down_worker, in_flight)

      assert {^ref_c, ^old_c, _rec_mon, ^scratch_c, ^target_c, true,
              {:crash_reconciling, :killed}} =
               crash_reconciling.agent_connection.in_flight_project_moves[id_c]

      assert_receive {:working_folder_blocked, _rec_pid}

      # Session restarts to new_c (which persisted canon_c) before crash-reconcile completes.
      new_c =
        start_session(
          session_id: id_c,
          provider_opts: [working_folder: {:project, canon_c}, project_root: canon_c]
        )

      reconciled =
        crash_reconciling
        |> Conversations.update(id_c, &Conversation.refresh_session_pid(&1, old_c, new_c))
        |> ProjectMove.session_restarted(id_c, old_c, new_c)
        |> await_editor_move_event()

      assert reconciled.agent_connection.in_flight_project_moves == %{}
      assert reconciled.agent_connection.scratch_transfer_watches == %{}
      assert reconciled.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_c}} = Conversations.fetch(reconciled, id_c)
      assert File.exists?(Path.join(dir_c, "proto.ex"))
      assert reconciled.shell_runtime.state.notice.message =~ "Moved chat to"
      assert reconciled.shell_runtime.state.notice.message =~ "could not be confirmed"
      refute reconciled.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert [err_card] = reconciled.feedback.notifications.items
      assert err_card.repeat_count == 1
      assert err_card.title =~ "could not be confirmed"
    end

    test "folder-only retry to the same project before restart reconcile completes retains the earlier scratch check",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-folder-only-retry-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_1 = "session-folder-only-retry-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoFolderOnlyRetry do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, true) end)
      target_1 = Path.join(outside_base, "folder-only-target")
      File.mkdir_p!(Path.join(target_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)

      prompted =
        base_state
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}
      Process.exit(old_1, :kill)
      after_exit = await_editor_move_event(in_flight)

      assert {_ref_1, ^target_1, :unmoved} =
               after_exit.agent_connection.early_exit_scratch_checks[id_1]

      # Replacement session starts ALREADY in {:project, canon_1} because old_1 saved it.
      new_1 =
        start_session(
          session_id: id_1,
          provider_opts: [working_folder: {:project, canon_1}, project_root: canon_1]
        )

      restarted =
        after_exit
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_1, ^new_1, _, _, _, _, _}} =
                       reconcile_1

      # Folder-only retry (move_files? == false) to the same target_1 runs before reconcile_1 arrives.
      preparing_retry =
        dispatch_editor_event(
          restarted,
          {:agent_event, new_1, {:move_to_project_requested, id_1, target_1, false}}
        )

      # Prepared arrives -> starts folder-only execute (in_flight with move_files? == false).
      in_flight_retry = await_editor_move_event(preparing_retry)

      assert {_r2, ^new_1, _m2, _, ^target_1, false, :executing} =
               in_flight_retry.agent_connection.in_flight_project_moves[id_1]

      # 1. Without :working_folder_changed during the folder-only retry, {:ok, canon_1, false, false}
      # retains early_exit_scratch_checks until held reconcile_1 reports it once.
      after_direct_retry = await_editor_move_event(in_flight_retry)

      assert {_ref_1, ^target_1, :unmoved} =
               after_direct_retry.agent_connection.early_exit_scratch_checks[id_1]

      assert after_direct_retry.feedback.notifications.items == []

      done_direct = dispatch_editor_event(after_direct_retry, reconcile_1)
      assert done_direct.agent_connection.early_exit_scratch_checks == %{}
      assert File.exists?(Path.join(dir_1, "proto.ex"))
      assert done_direct.shell_runtime.state.notice.message =~ "scratch files were not moved"
      assert [direct_card] = done_direct.feedback.notifications.items
      assert direct_card.repeat_count == 1

      # 2. If :working_folder_changed arrives while a folder-only (move_files?: false) retry is in
      # flight, it is NOT deferred behind the folder-only move: it reports immediately once,
      # the folder-only completion does not drop it, and held reconcile_1 does not duplicate it.
      in_flight_retry_2 =
        restarted
        |> dispatch_editor_event(
          {:agent_event, new_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      during_retry =
        dispatch_editor_event(
          in_flight_retry_2,
          {:agent_event, new_1, {:working_folder_changed, id_1, {:project, canon_1}}}
        )

      assert during_retry.agent_connection.early_exit_scratch_checks == %{}
      assert [during_card] = during_retry.feedback.notifications.items
      assert during_card.repeat_count == 1
      assert during_card.title =~ "scratch files were not moved"

      after_retry = await_editor_move_event(during_retry)
      assert [after_card] = after_retry.feedback.notifications.items
      assert after_card.repeat_count == 1

      # Held reconcile_1 arrives and preserves the single failure card without duplication.
      done = dispatch_editor_event(after_retry, reconcile_1)
      assert done.agent_connection.early_exit_scratch_checks == %{}
      assert File.exists?(Path.join(dir_1, "proto.ex"))
      assert [err_card] = done.feedback.notifications.items
      assert err_card.repeat_count == 1
      assert err_card.title =~ Project.collapse_home(canon_1)
      assert err_card.title =~ "scratch files were not moved"
    end

    test "terminal session_stopped pops outstanding early-exit scratch checks and reports unmoved and unconfirmed destinations separately from a later move",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-early-exit-stop-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. :unmoved early exit superseded by a later approval before terminal stop.
      id_a = "session-early-exit-stop-unmoved-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      File.mkdir_p!(dir_a)
      File.write!(Path.join(dir_a, "proto.ex"), "defmodule ProtoEarlyStopA do end")
      on_exit(fn -> File.rm_rf(dir_a) end)

      old_a = spawn(fn -> blocking_session_loop(parent, scratch_a, true) end)
      target_a1 = Path.join(outside_base, "early-stop-first-a")
      target_a2 = Path.join(outside_base, "early-stop-second-a")
      File.mkdir_p!(Path.join(target_a1, ".git"))
      File.mkdir_p!(Path.join(target_a2, ".git"))
      {:ok, canon_a1} = Minga.Project.Root.canonical_path(target_a1)

      prompted_a =
        base_state
        |> attach_session(id_a, old_a)
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, old_a, {:move_to_project_requested, id_a, target_a1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a1}}
      Process.exit(old_a, :kill)
      after_exit_a = await_editor_move_event(in_flight_a)

      new_a = spawn(fn -> blocking_session_loop(parent, scratch_a, :block_reconcile_read) end)
      on_exit(fn -> send(new_a, :stop) end)

      restarted_a =
        after_exit_a
        |> Conversations.update(id_a, &Conversation.refresh_session_pid(&1, old_a, new_a))
        |> ProjectMove.session_restarted(id_a, old_a, new_a)

      assert_receive {:working_folder_blocked, _rec_a}

      # Later approval for target_a2 replaces restart_pending_project_moves while busy/preparing.
      after_later_a =
        restarted_a
        |> Conversations.update(id_a, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, new_a, {:move_to_project_requested, id_a, target_a2, true}}
        )

      assert after_later_a.agent_connection.restart_pending_project_moves == %{}

      assert {_ref_a, ^target_a1, :unmoved} =
               after_later_a.agent_connection.early_exit_scratch_checks[id_a]

      stopped_a = ProjectMove.session_stopped(after_later_a, id_a)

      assert stopped_a.agent_connection.early_exit_scratch_checks == %{}
      assert stopped_a.shell_runtime.state.notice.message =~ Project.collapse_home(target_a2)
      assert stopped_a.shell_runtime.state.notice.message =~ "the chat session ended"

      assert [card_a] = stopped_a.feedback.notifications.items
      assert card_a.repeat_count == 1
      assert card_a.title =~ Project.collapse_home(target_a1)
      assert card_a.title =~ "were not moved"

      # 2. :unconfirmed early check (crash-reconcile across restart) superseded by a later approval.
      id_b = "session-early-exit-stop-unconfirmed-#{System.unique_integer([:positive])}"
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)
      File.mkdir_p!(dir_b)
      File.write!(Path.join(dir_b, "proto.ex"), "defmodule ProtoEarlyStopB do end")
      on_exit(fn -> File.rm_rf(dir_b) end)

      old_b = spawn(fn -> blocking_session_loop(parent, scratch_b, :block_reconcile) end)
      target_b1 = Path.join(outside_base, "early-stop-first-b")
      target_b2 = Path.join(outside_base, "early-stop-second-b")
      File.mkdir_p!(Path.join(target_b1, ".git"))
      File.mkdir_p!(Path.join(target_b2, ".git"))
      {:ok, canon_b1} = Minga.Project.Root.canonical_path(target_b1)

      prompted_b =
        %{
          stopped_a
          | feedback: %{
              stopped_a.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b, old_b)
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, old_b, {:move_to_project_requested, id_b, target_b1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      in_flight_b = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)

      {ref_b, _epoch_b} = Map.fetch!(in_flight_b.agent_connection.project_move_requests, id_b)

      assert {^ref_b, ^old_b, mon_b, ^scratch_b, ^target_b1, true, :executing} =
               in_flight_b.agent_connection.in_flight_project_moves[id_b]

      assert_receive {:change_working_folder_blocked, worker_b, {:project, ^canon_b1}}
      Process.exit(worker_b, :kill)
      assert_receive {:DOWN, ^mon_b, :process, ^worker_b, :killed} = down_b
      {:noreply, crash_reconciling_b} = MingaEditor.handle_info(down_b, in_flight_b)
      assert_receive {:working_folder_blocked, _rec_b_old}

      new_b = spawn(fn -> blocking_session_loop(parent, scratch_b, :block_reconcile_read) end)
      on_exit(fn -> send(new_b, :stop) end)

      restarted_b =
        crash_reconciling_b
        |> Conversations.update(id_b, &Conversation.refresh_session_pid(&1, old_b, new_b))
        |> ProjectMove.session_restarted(id_b, old_b, new_b)

      assert_receive {:working_folder_blocked, _rec_b_new}

      after_later_b =
        restarted_b
        |> Conversations.update(id_b, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, new_b, {:move_to_project_requested, id_b, target_b2, true}}
        )

      assert {_ref_b, ^target_b1, :unconfirmed} =
               after_later_b.agent_connection.early_exit_scratch_checks[id_b]

      stopped_b = ProjectMove.session_stopped(after_later_b, id_b)

      assert stopped_b.agent_connection.early_exit_scratch_checks == %{}
      assert stopped_b.shell_runtime.state.notice.message =~ Project.collapse_home(target_b2)
      assert stopped_b.shell_runtime.state.notice.message =~ "the chat session ended"

      assert [card_b] = stopped_b.feedback.notifications.items
      assert card_b.repeat_count == 1
      assert card_b.title =~ Project.collapse_home(target_b1)
      assert card_b.title =~ "could not be confirmed"
    end

    test "manual MoveToProject prompt keeps retained scratch confirmation on Escape and reports superseded confirmation on Enter",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        session_a: session_a,
        id_a: id_a
      } = setup_two_scratch_conversations(dir, files_a: [{"draft.txt", "hello"}])

      target_1 = Path.join(dir, "manual-prompt-retained-first")
      target_2 = Path.join(dir, "manual-prompt-entered-second")
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      # 1. Retain a tool-approved scratch confirmation for target_1 while another prompt blocks modal.
      blocked_state = PromptUI.open(base_state, MovePrompt, default: target_2)

      retained_state =
        blocked_state
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_1, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:status_changed, :idle}})
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(retained_state), id_a)

      assert retained_state.shell_runtime.state.notice.message =~
               "close the active modal"

      # 2. Pressing Escape closes MovePrompt and opens the retained MoveToProjectConfirm for target_1.
      escaped = Router.route_key(retained_state, 27, 0)

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending_1}}}} =
               escaped.shell_runtime.state.modal

      assert {:create, ^target_1} = pending_1.target
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(escaped), id_a)

      # Re-open MovePrompt while target_1 confirmation is retained (retiring open confirm first or replacing).
      prompt_with_retained =
        escaped
        |> ModalWorkflow.dismiss()
        |> EditorState.put_pending_project_move_confirm(id_a, pending_1)
        |> PromptUI.open(MovePrompt, default: target_2)

      # 3. Pressing Enter submits target_2 and explains that target_1's scratch confirmation was superseded.
      submitted = Router.route_key(prompt_with_retained, 13, 0)

      assert ProjectMove.pending_scratch_confirmations(submitted) == %{}
      assert submitted.shell_runtime.state.notice.message =~ "Superseded pending move to"
      assert submitted.shell_runtime.state.notice.message =~ Project.collapse_home(target_1)
      assert submitted.shell_runtime.state.notice.message =~ "scratch confirmation cleared"

      confirm_prompted = await_editor_move_event(submitted)

      assert {:prompt,
              %{
                prompt_ui: %{
                  handler: MoveToProjectConfirm,
                  context: %{pending: pending_2} = ctx_2
                }
              }} =
               confirm_prompted.shell_runtime.state.modal

      assert {:existing, ^canon_2} = pending_2.target

      completed =
        "y"
        |> MoveToProjectConfirm.on_submit(ModalWorkflow.close(confirm_prompted), ctx_2)
        |> await_editor_move_event()

      assert Session.working_folder(session_a) == {:project, canon_2}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(completed, id_a)
      assert File.exists?(Path.join(canon_2, "draft.txt"))
      assert completed.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"
    end

    test "restart reconcile retries timed-out folder reads without a folder-change event and reports unresolved outcomes on exhaustion or task-start failure",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-unobserved-reconcile-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Attempt 1 returns nil (simulating timeout); retry reads canon_t without :working_folder_changed.
      id_t = "session-reconcile-timeout-#{System.unique_integer([:positive])}"
      {:scratch, dir_t} = scratch_t = WorkingFolder.scratch(id_t)
      File.mkdir_p!(dir_t)
      File.write!(Path.join(dir_t, "proto.ex"), "defmodule ProtoTimeoutReconcile do end")
      on_exit(fn -> File.rm_rf(dir_t) end)

      old_t = spawn(fn -> blocking_session_loop(parent, scratch_t, true) end)
      target_t = Path.join(outside_base, "timeout-reconcile-target")
      File.mkdir_p!(Path.join(target_t, ".git"))
      {:ok, canon_t} = Minga.Project.Root.canonical_path(target_t)

      prompted_t =
        base_state
        |> attach_session(id_t, old_t)
        |> ConversationWorkflow.open(id_t)
        |> dispatch_editor_event(
          {:agent_event, old_t, {:move_to_project_requested, id_t, target_t, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_t}}} =
               prompted_t.shell_runtime.state.modal

      in_flight_t = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_t), ctx_t)
      assert_receive {:change_working_folder_blocked, _worker_t, {:project, ^canon_t}}
      Process.exit(old_t, :kill)
      after_exit_t = await_editor_move_event(in_flight_t)

      new_t = spawn(fn -> blocking_session_loop(parent, {:project, canon_t}, :nil_once) end)
      on_exit(fn -> send(new_t, :stop) end)

      restarted_t =
        after_exit_t
        |> Conversations.update(id_t, &Conversation.refresh_session_pid(&1, old_t, new_t))
        |> ProjectMove.session_restarted(id_t, old_t, new_t)

      # Attempt 1 delivers committed == nil -> retains check + schedules async retry!
      after_attempt_1 = await_editor_move_event(restarted_t)

      assert {_ref_t, ^target_t, :unmoved} =
               after_attempt_1.agent_connection.early_exit_scratch_checks[id_t]

      assert {:retired_executing, _, _, ^target_t, true} =
               after_attempt_1.agent_connection.restart_pending_project_moves[id_t]

      assert after_attempt_1.agent_connection.restart_reconcile_retries[id_t] == 1

      # Attempt 2 recovers canon_t automatically with zero :working_folder_changed events injected.
      recovered_t = await_editor_move_event(after_attempt_1)
      assert recovered_t.agent_connection.early_exit_scratch_checks == %{}
      assert recovered_t.agent_connection.restart_pending_project_moves == %{}
      assert recovered_t.agent_connection.restart_reconcile_retries == %{}
      assert {:ok, %{project_root: ^canon_t}} = Conversations.fetch(recovered_t, id_t)
      assert canon_t in Project.known_projects(recovered_t.interaction.project_server)
      assert [card_recovered_t] = recovered_t.feedback.notifications.items
      assert card_recovered_t.repeat_count == 1
      assert card_recovered_t.title =~ Project.collapse_home(canon_t)
      assert card_recovered_t.title =~ "scratch files were not moved"

      # 2. Exhausted retry budget (max_reconcile_retries: 0) reports unresolved outcome and clears state.
      id_e = "session-reconcile-exhausted-#{System.unique_integer([:positive])}"
      {:scratch, dir_e} = scratch_e = WorkingFolder.scratch(id_e)
      File.mkdir_p!(dir_e)
      File.write!(Path.join(dir_e, "proto.ex"), "defmodule ProtoExhaustedReconcile do end")
      on_exit(fn -> File.rm_rf(dir_e) end)

      old_e = spawn(fn -> blocking_session_loop(parent, scratch_e, true) end)
      target_e = Path.join(outside_base, "exhausted-reconcile-target")
      File.mkdir_p!(Path.join(target_e, ".git"))
      {:ok, canon_e} = Minga.Project.Root.canonical_path(target_e)

      prompted_e =
        %{
          recovered_t
          | feedback: %{
              recovered_t.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_e, old_e)
        |> ConversationWorkflow.open(id_e)
        |> dispatch_editor_event(
          {:agent_event, old_e, {:move_to_project_requested, id_e, target_e, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_e}}} =
               prompted_e.shell_runtime.state.modal

      in_flight_e = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_e), ctx_e)
      assert_receive {:change_working_folder_blocked, _worker_e, {:project, ^canon_e}}
      Process.exit(old_e, :kill)
      after_exit_e = await_editor_move_event(in_flight_e)

      new_e = spawn(fn -> blocking_session_loop(parent, {:project, canon_e}, :nil_always) end)
      on_exit(fn -> send(new_e, :stop) end)

      exhausted_e =
        after_exit_e
        |> Conversations.update(id_e, &Conversation.refresh_session_pid(&1, old_e, new_e))
        |> ProjectMove.session_restarted(id_e, old_e, new_e, max_reconcile_retries: 0)
        |> await_editor_move_event()

      # Unknown outcome is explicitly reported (never claiming interrupted) and retains resync state.
      assert {_ref_e, ^target_e, :unmoved} =
               exhausted_e.agent_connection.early_exit_scratch_checks[id_e]

      assert {:retired_executing, _, ^target_e, true} =
               exhausted_e.agent_connection.pending_folder_resyncs[id_e]

      assert exhausted_e.agent_connection.restart_pending_project_moves == %{}
      assert exhausted_e.agent_connection.restart_reconcile_retries == %{}
      assert [card_e] = exhausted_e.feedback.notifications.items
      assert card_e.repeat_count == 1
      assert card_e.title =~ Project.collapse_home(target_e)
      assert card_e.title =~ "Could not confirm whether chat or scratch files moved"
      refute card_e.title =~ "was interrupted"

      # Once replacement becomes responsive, switching/resyncing recovers canon_e with no folder-change event.
      send(new_e, :recover_folder)

      resynced_e =
        exhausted_e
        |> ProjectMove.resync_pending_folder(id_e)
        |> await_editor_move_event()

      assert resynced_e.agent_connection.pending_folder_resyncs == %{}
      assert resynced_e.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_e}} = Conversations.fetch(resynced_e, id_e)
      assert canon_e in Project.known_projects(resynced_e.interaction.project_server)
      assert Project.root(resynced_e.interaction.project_server) == canon_e
      assert resynced_e.shell_runtime.state.notice.message =~ "scratch files were not moved"

      # 3. Task-start failure in start_restart_reconcile also reports unresolved outcome and retains resync state.
      {:ok, bounded_sup} = Task.Supervisor.start_link(max_children: 0)
      on_exit(fn -> if Process.alive?(bounded_sup), do: Supervisor.stop(bounded_sup) end)

      id_s = "session-reconcile-start-error-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id_s)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoStartErrReconcile do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)
      target_s = Path.join(outside_base, "start-err-reconcile-target")
      File.mkdir_p!(Path.join(target_s, ".git"))
      {:ok, canon_s} = Minga.Project.Root.canonical_path(target_s)

      prompted_s =
        %{
          resynced_e
          | feedback: %{
              resynced_e.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_s, old_s)
        |> ConversationWorkflow.open(id_s)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id_s, target_s, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_s}}} =
               prompted_s.shell_runtime.state.modal

      in_flight_s = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_s), ctx_s)
      assert_receive {:change_working_folder_blocked, _worker_s, {:project, ^canon_s}}
      Process.exit(old_s, :kill)
      after_exit_s = await_editor_move_event(in_flight_s)

      new_s = spawn(fn -> blocking_session_loop(parent, {:project, canon_s}, false) end)
      on_exit(fn -> send(new_s, :stop) end)

      after_start_err =
        after_exit_s
        |> Conversations.update(id_s, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id_s, old_s, new_s, task_supervisor: bounded_sup)

      assert {_ref_s, ^target_s, :unmoved} =
               after_start_err.agent_connection.early_exit_scratch_checks[id_s]

      assert {:retired_executing, _, ^target_s, true} =
               after_start_err.agent_connection.pending_folder_resyncs[id_s]

      assert after_start_err.agent_connection.restart_pending_project_moves == %{}
      assert after_start_err.agent_connection.restart_reconcile_retries == %{}
      assert [card_s] = after_start_err.feedback.notifications.items
      assert card_s.repeat_count == 1
      assert card_s.title =~ Project.collapse_home(target_s)
      assert card_s.title =~ "Could not confirm whether chat or scratch files moved"
      refute card_s.title =~ "was interrupted"

      # Reopening/resyncing resolves the saved canon_s after task-start failure too.
      resynced_s =
        after_start_err
        |> ConversationWorkflow.open(id_s)
        |> await_editor_move_event()

      assert resynced_s.agent_connection.pending_folder_resyncs == %{}
      assert resynced_s.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_s}} = Conversations.fetch(resynced_s, id_s)
      assert resynced_s.shell_runtime.state.notice.message =~ "scratch files were not moved"
    end

    test "failed watched scratch transfer for an earlier move is published immediately instead of deferred behind a later move's restart",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-earlier-watch-later-restart-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_w = "session-earlier-watch-later-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_w} = scratch_w = WorkingFolder.scratch(id_w)
      File.mkdir_p!(dir_w)
      File.write!(Path.join(dir_w, "proto.ex"), "defmodule ProtoEarlierWatch do end")
      on_exit(fn -> File.rm_rf(dir_w) end)

      old_w = spawn(fn -> blocking_session_loop(parent, scratch_w, :commit_before_block) end)
      on_exit(fn -> send(old_w, :stop) end)

      target_1 = Path.join(outside_base, "earlier-watch-first")
      target_2 = Path.join(outside_base, "earlier-watch-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      # Pre-create collision in target_1 AFTER prepare passes? Use a blocking worker_1 that crashes with :DOWN!
      prompted_1 =
        base_state
        |> attach_session(id_w, old_w)
        |> ConversationWorkflow.open(id_w)
        |> dispatch_editor_event(
          {:agent_event, old_w, {:move_to_project_requested, id_w, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_w)
      assert_receive {:change_working_folder_blocked, worker_1, {:project, ^canon_1}}

      # 1. old_w restarts to mid_w while Move 1 (ref_1) is still blocked -> ref_1 becomes a watch.
      mid_w = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, true) end)
      on_exit(fn -> send(mid_w, :stop) end)

      restarted_1 =
        in_flight_1
        |> Conversations.update(id_w, &Conversation.refresh_session_pid(&1, old_w, mid_w))
        |> ProjectMove.session_restarted(id_w, old_w, mid_w)
        |> await_editor_move_event()

      assert %{^ref_1 => {^id_w, mon_1, ^scratch_w, ^target_1, :pending}} =
               restarted_1.agent_connection.scratch_transfer_watches

      # 2. A later Move 2 (ref_2) starts executing on mid_w, then mid_w restarts to new_w!
      in_flight_2 =
        restarted_1
        |> dispatch_editor_event(
          {:agent_event, mid_w, {:move_to_project_requested, id_w, target_2, false}}
        )
        |> await_editor_move_event()

      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_w)
      assert ref_2 != ref_1
      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_2}}

      new_w =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, :block_reconcile_read) end)

      on_exit(fn -> send(new_w, :stop) end)

      restarted_2 =
        in_flight_2
        |> Conversations.update(id_w, &Conversation.refresh_session_pid(&1, mid_w, new_w))
        |> ProjectMove.session_restarted(id_w, mid_w, new_w)

      assert_receive {:working_folder_blocked, _rec_2}

      assert {:retired_executing, ^ref_2, _, ^target_2, false} =
               restarted_2.agent_connection.restart_pending_project_moves[id_w]

      # 3. Move 1's watched worker (ref_1 != ref_2) crashes BEFORE reconcile_2 completes.
      Process.exit(worker_1, :kill)
      assert_receive {:DOWN, ^mon_1, :process, ^worker_1, :killed} = down_1

      {:noreply, after_early_watch_down} = MingaEditor.handle_info(down_1, restarted_2)

      # ref_1 must be consumed and published immediately rather than deferred behind ref_2!
      refute Map.has_key?(after_early_watch_down.agent_connection.scratch_transfer_watches, ref_1)

      assert [card_1] = after_early_watch_down.feedback.notifications.items
      assert card_1.repeat_count == 1
      assert card_1.title =~ Project.collapse_home(target_1)
      assert card_1.title =~ "did not complete"

      # Reconcile for Move 2 still completes independently without dropping card_1.
      send(new_w, :unblock_reconcile)
      done = await_editor_move_event(after_early_watch_down)
      assert done.agent_connection.restart_pending_project_moves == %{}
      assert [card_1_after] = done.feedback.notifications.items
      assert card_1_after.title == card_1.title
    end

    test "restart reconciliation reports both an earlier move's unmoved scratch check and a later interrupted move",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-both-a-and-b-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_m = "session-both-a-and-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_m} = scratch_m = WorkingFolder.scratch(id_m)
      File.mkdir_p!(dir_m)
      File.write!(Path.join(dir_m, "proto.ex"), "defmodule ProtoBothAAndB do end")
      on_exit(fn -> File.rm_rf(dir_m) end)

      old_m = spawn(fn -> blocking_session_loop(parent, scratch_m, true) end)
      target_a = Path.join(outside_base, "both-first-a")
      target_b = Path.join(outside_base, "both-second-b")
      File.mkdir_p!(Path.join(target_a, ".git"))
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      # 1. Move A exits early after saving canon_a without transferring Scratch files.
      prompted_a =
        base_state
        |> attach_session(id_m, old_m)
        |> ConversationWorkflow.open(id_m)
        |> dispatch_editor_event(
          {:agent_event, old_m, {:move_to_project_requested, id_m, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}
      Process.exit(old_m, :kill)
      after_exit_a = await_editor_move_event(in_flight_a)

      assert {_ref_a, ^target_a, :unmoved} =
               after_exit_a.agent_connection.early_exit_scratch_checks[id_m]

      # 2. Before reconcile_a is applied, mid_m starts Move B (target_b) and exits before saving target_b.
      mid_m = spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, true) end)
      on_exit(fn -> send(mid_m, :stop) end)

      restarted_a =
        after_exit_a
        |> Conversations.update(id_m, &Conversation.refresh_session_pid(&1, old_m, mid_m))
        |> ProjectMove.session_restarted(id_m, old_m, mid_m)

      # Hold reconcile_a out of band so early_exit_scratch_checks stays pending while Move B executes.
      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_m, ^mid_m, _, _, _, _, _}}

      in_flight_b =
        restarted_a
        |> dispatch_editor_event(
          {:agent_event, mid_m, {:move_to_project_requested, id_m, target_b, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_b, {:project, ^canon_b}}
      Process.exit(mid_m, :kill)
      after_exit_b = await_editor_move_event(in_flight_b)

      # 3. new_m restarts in canon_a (Move A committed canon_a, Move B interrupted before canon_b).
      new_m =
        start_session(
          session_id: id_m,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      reconciled =
        after_exit_b
        |> Conversations.update(id_m, &Conversation.refresh_session_pid(&1, mid_m, new_m))
        |> ProjectMove.session_restarted(id_m, mid_m, new_m)
        |> await_editor_move_event()

      assert reconciled.agent_connection.early_exit_scratch_checks == %{}
      assert reconciled.agent_connection.restart_pending_project_moves == %{}

      # Both Move A's unmoved scratch outcome AND Move B's interrupted move outcome are reported!
      assert [card_a] = reconciled.feedback.notifications.items
      assert card_a.repeat_count == 1
      assert card_a.title =~ Project.collapse_home(canon_a)
      assert card_a.title =~ "scratch files were not moved"

      assert reconciled.shell_runtime.state.notice.message =~ Project.collapse_home(target_b)

      assert reconciled.shell_runtime.state.notice.message =~
               "was interrupted when the chat session restarted"
    end

    test "stale restart reconcile result is ignored when the replacement session exits and records newer move recovery before the next restart",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-stale-token-exit-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-stale-token-exit-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoStaleTokenExit do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)
      target_1 = Path.join(outside_base, "stale-token-first")
      target_2 = Path.join(outside_base, "stale-token-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      # 1. Move 1 exits early on old_1; mid_1 restarts and reconcile_1 is held before delivery.
      prompted_1 =
        base_state
        |> attach_session(id, old_1)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}
      Process.exit(old_1, :kill)
      after_exit_1 = await_editor_move_event(in_flight_1)

      mid_1 = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)

      restarted_1 =
        after_exit_1
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_1, mid_1))
        |> ProjectMove.session_restarted(id, old_1, mid_1)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^mid_1, _, _, _, _, _}} =
                       held_reconcile_1

      # 2. While Conversation still resolves to mid_1, Move 2 starts on mid_1 and mid_1 exits!
      prompted_2 =
        restarted_1
        |> dispatch_editor_event(
          {:agent_event, mid_1, {:move_to_project_requested, id, target_2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_2}}
      Process.exit(mid_1, :kill)
      after_exit_2 = await_editor_move_event(in_flight_2)

      assert {:retired_executing, ref_2, ^scratch_s, ^target_2, true} =
               after_exit_2.agent_connection.restart_pending_project_moves[id]

      assert {^ref_2, ^target_2, :unmoved} =
               after_exit_2.agent_connection.early_exit_scratch_checks[id]

      # 3. Held reconcile_1 arrives BEFORE new_2 restarts while session still resolves to dead mid_1.
      after_stale = dispatch_editor_event(after_exit_2, held_reconcile_1)

      # Stale reconcile_1 must NOT consume or delete Move 2's newer recovery records!
      assert {:retired_executing, ^ref_2, ^scratch_s, ^target_2, true} =
               after_stale.agent_connection.restart_pending_project_moves[id]

      assert {^ref_2, ^target_2, :unmoved} =
               after_stale.agent_connection.early_exit_scratch_checks[id]

      # 4. new_2 restarts in canon_2 and consumes Move 2's recovery records cleanly.
      new_2 =
        start_session(
          session_id: id,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      done =
        after_stale
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, mid_1, new_2))
        |> ProjectMove.session_restarted(id, mid_1, new_2)
        |> await_editor_move_event()

      assert done.agent_connection.restart_pending_project_moves == %{}
      assert done.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done, id)
      assert [card_2] = done.feedback.notifications.items
      assert card_2.repeat_count == 1
      assert card_2.title =~ Project.collapse_home(canon_2)
      assert card_2.title =~ "scratch files were not moved"
    end

    test "idle background replacement with successful folder read and timed-out status read retries status and executes queued move",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        session_a: old_a,
        id_a: id_a,
        id_b: id_b
      } = setup_two_scratch_conversations(dir, files_a: [])

      initial_root = Project.root(base_state.interaction.project_server)
      initial_tree = base_state.workspace.file_tree.project_root

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-status-retry-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      target_a = Path.join(outside_base, "bg-status-retry-target")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      # Switch foreground to chat B, queue move for busy background chat A.
      queued_bg_state =
        base_state
        |> ConversationWorkflow.open(id_b)
        |> Conversations.update(id_a, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, old_a, {:move_to_project_requested, id_a, target_a, true}}
        )

      assert ProjectMove.pending_tool_moves(queued_bg_state) == %{id_a => target_a}

      # 1. Idle replacement returns working folder on attempt 1, nil display_status once, then :idle.
      parent = self()
      {:scratch, dir_a} = WorkingFolder.scratch(id_a)
      new_a = spawn(fn -> blocking_session_loop(parent, {:scratch, dir_a}, :status_nil_once) end)
      on_exit(fn -> send(new_a, :stop) end)

      restarted =
        queued_bg_state
        |> Conversations.update(id_a, &Conversation.refresh_session_pid(&1, old_a, new_a))
        |> ProjectMove.session_restarted(id_a, old_a, new_a)

      # Attempt 1 reads folder, sees live_status == nil -> retains queued move & retries status!
      after_attempt_1 = await_editor_move_event(restarted)
      assert ProjectMove.pending_tool_moves(after_attempt_1) == %{id_a => target_a}
      assert after_attempt_1.agent_connection.restart_reconcile_retries[id_a] == 1

      # Attempt 2 reads :idle, settles, prepares, and executes the queued move to target_a!
      done =
        after_attempt_1
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert ProjectMove.pending_tool_moves(done) == %{}
      assert done.agent_connection.restart_reconcile_retries == %{}
      assert {:ok, %{status: :idle, project_root: ^canon_a}} = Conversations.fetch(done, id_a)
      # Active workspace and file tree do not switch to background chat A's canon_a.
      assert Project.root(done.interaction.project_server) == initial_root
      assert done.workspace.file_tree.project_root == initial_tree
      assert initial_root != canon_a

      # 2. If status retries exhaust (max_reconcile_retries: 0), reports failure card and clears queue.
      target_e = Path.join(outside_base, "bg-status-exhausted-target")
      File.mkdir_p!(Path.join(target_e, ".git"))
      old_e = spawn(fn -> blocking_session_loop(parent, {:scratch, dir_a}, false) end)

      new_e =
        spawn(fn -> blocking_session_loop(parent, {:scratch, dir_a}, :status_nil_always) end)

      on_exit(fn ->
        send(old_e, :stop)
        send(new_e, :stop)
      end)

      id_e = "session-status-exhausted-#{System.unique_integer([:positive])}"
      {:scratch, dir_e} = WorkingFolder.scratch(id_e)
      File.mkdir_p!(dir_e)
      on_exit(fn -> File.rm_rf(dir_e) end)

      exhausted =
        %{
          done
          | feedback: %{done.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_e, old_e)
        |> Conversations.update(id_e, &Conversation.set_status(&1, :thinking))
        |> dispatch_editor_event(
          {:agent_event, old_e, {:move_to_project_requested, id_e, target_e, true}}
        )
        |> Conversations.update(id_e, &Conversation.refresh_session_pid(&1, old_e, new_e))
        |> ProjectMove.session_restarted(id_e, old_e, new_e, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert ProjectMove.pending_tool_moves(exhausted) == %{}
      assert exhausted.agent_connection.restart_reconcile_retries == %{}
      assert [card_e] = exhausted.feedback.notifications.items
      assert card_e.repeat_count == 1
      assert card_e.title =~ "Could not confirm chat turn status"
      assert card_e.title =~ Project.collapse_home(target_e)
    end

    test "closing a chat pane retires its open MoveToProjectConfirm, rejects confirmation while closed, and restores it on reopen",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        session_a: session_a,
        id_a: id_a,
        scratch_a: scratch_a
      } =
        setup_two_scratch_conversations(dir,
          files_a: [{"proto.ex", "defmodule ProtoClose do end"}]
        )

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-pane-close-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      target_a = Path.join(outside_base, "pane-close-target")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      prompted =
        base_state
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      # Closing the chat pane retires the global prompt while retaining the confirmation and request.
      closed = ConversationWorkflow.close_conversation(prompted, id_a)

      assert closed.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(closed), id_a)
      assert Map.has_key?(closed.agent_connection.project_move_requests, id_a)

      # Answering the stale prompt context while the chat pane is closed must NOT execute the move!
      rejected = MoveToProjectConfirm.on_submit("y", closed, ctx)
      refute_received {:project_move_event, _}
      assert Session.working_folder(session_a) == scratch_a
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(rejected), id_a)

      # Reopening the chat pane restores the MoveToProjectConfirm prompt and allows answering it.
      reopened = ConversationWorkflow.open(rejected, id_a)

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: reopened_ctx}}} =
               reopened.shell_runtime.state.modal

      moved =
        "y"
        |> MoveToProjectConfirm.on_submit(ModalWorkflow.close(reopened), reopened_ctx)
        |> await_editor_move_event()

      assert Session.working_folder(session_a) == {:project, canon_a}
      assert File.exists?(Path.join(canon_a, "proto.ex"))
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(moved, id_a)
    end

    test "deferred folder resync survives a failed subsequent move and retries when the replacement times out transiently",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-resync-survives-fail-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-resync-survives-fail-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoResyncSurvives do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)
      target_1 = Path.join(outside_base, "resync-first-committed")
      File.mkdir_p!(Path.join(target_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)

      prompted =
        base_state
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
      assert_receive {:change_working_folder_blocked, _worker, {:project, ^canon_1}}
      Process.exit(old_s, :kill)
      after_exit = await_editor_move_event(in_flight)

      # Initial restart reads exhaust while replacement already holds canon_1.
      new_s = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, :nil_always) end)
      on_exit(fn -> send(new_s, :stop) end)

      exhausted =
        after_exit
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert {:retired_executing, _, ^target_1, true} =
               exhausted.agent_connection.pending_folder_resyncs[id]

      # Starting a new move that fails (e.g. invalid relative path) must NOT discard pending_folder_resyncs!
      after_failed_new_move =
        exhausted
        |> ProjectMove.submit_target("relative/bad/path")
        |> await_editor_move_event()

      assert {:retired_executing, _, ^target_1, true} =
               after_failed_new_move.agent_connection.pending_folder_resyncs[id]

      # Deferred resync has a bounded retry budget: timeout once (:nil_once), then succeed on attempt 2!
      send(new_s, :recover_folder_once)

      resync_attempt_1 =
        after_failed_new_move
        |> ProjectMove.resync_pending_folder(id)
        |> await_editor_move_event()

      assert resync_attempt_1.agent_connection.restart_reconcile_retries[id] == 0

      recovered = await_editor_move_event(resync_attempt_1)
      assert recovered.agent_connection.pending_folder_resyncs == %{}
      assert recovered.agent_connection.early_exit_scratch_checks == %{}
      assert recovered.agent_connection.restart_reconcile_retries == %{}
      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(recovered, id)
      assert Project.root(recovered.interaction.project_server) == canon_1
      assert recovered.shell_runtime.state.notice.message =~ "scratch files were not moved"
    end

    test "exhausted replacement folder reads publish a worker-confirmed scratch transfer outcome and keep folder resync pending",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-worker-confirmed-exhausted-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-worker-confirmed-exhausted-#{System.unique_integer([:positive])}"
      {:scratch, dir_w} = scratch_w = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_w)
      File.write!(Path.join(dir_w, "proto.ex"), "defmodule ProtoWorkerConfirmed do end")
      on_exit(fn -> File.rm_rf(dir_w) end)

      old_w = spawn(fn -> blocking_session_loop(parent, scratch_w, :block_cwf_success) end)
      on_exit(fn -> send(old_w, :stop) end)

      target_w = Path.join(outside_base, "worker-confirmed-target")
      File.mkdir_p!(Path.join(target_w, ".git"))
      {:ok, canon_w} = Minga.Project.Root.canonical_path(target_w)

      prompted =
        base_state
        |> attach_session(id, old_w)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_w, {:move_to_project_requested, id, target_w, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
      {ref_w, _epoch_w} = Map.fetch!(in_flight.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _worker_w, {:project, ^canon_w}}

      # old_w restarts to new_w (whose folder lookup returns nil) while worker_w is still running.
      new_w = spawn(fn -> blocking_session_loop(parent, {:project, canon_w}, :nil_always) end)
      on_exit(fn -> send(new_w, :stop) end)

      restarted =
        in_flight
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_w, new_w))
        |> ProjectMove.session_restarted(id, old_w, new_w, max_reconcile_retries: 0)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^new_w, nil, _, _, _, _}} =
                       held_reconcile_nil

      # Worker completes scratch transfer cleanly while restart_pending_project_moves still exists.
      send(old_w, :unblock_cwf)
      after_worker = await_editor_move_event(restarted)

      assert %{
               ^ref_w =>
                 {^id, _mon, ^scratch_w, ^target_w,
                  {:resolved, {:ok, ^canon_w, false, true}, false}}
             } =
               after_worker.agent_connection.scratch_transfer_watches

      # Now exhausted replacement folder read arrives -> keeps folder resync pending without claiming chat moved yet.
      after_exhaust = dispatch_editor_event(after_worker, held_reconcile_nil)

      assert after_exhaust.agent_connection.scratch_transfer_watches == %{}
      assert after_exhaust.agent_connection.restart_pending_project_moves == %{}

      assert {:awaiting_folder, ^ref_w, ^canon_w, {:ok, false, true}} =
               after_exhaust.agent_connection.pending_folder_resyncs[id]

      assert [%{title: awaiting_title_1}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 after_exhaust.feedback.notifications
               ).items

      assert awaiting_title_1 =~ "Moved scratch files to"
      assert awaiting_title_1 =~ "chat folder is still unconfirmed"
      refute awaiting_title_1 =~ "Moved chat"

      assert after_exhaust.shell_runtime.state.notice.message =~ "Moved scratch files to"

      assert after_exhaust.shell_runtime.state.notice.message =~
               "chat folder is still unconfirmed"

      refute after_exhaust.shell_runtime.state.notice.message =~ "Moved chat"
      assert File.exists?(Path.join(canon_w, "proto.ex"))

      # Ordering 1: Returning nil once with awaiting_folder remaining still retries resync and confirms chat moved.
      assert after_exhaust.agent_connection.early_exit_scratch_checks == %{}
      assert after_exhaust.agent_connection.restart_pending_project_moves == %{}
      assert ProjectMove.pending_tool_moves(after_exhaust) == %{}

      assert {:awaiting_folder, ^ref_w, ^canon_w, {:ok, false, true}} =
               after_exhaust.agent_connection.pending_folder_resyncs[id]

      send(new_w, :recover_folder_once)

      resync_attempt_1 =
        after_exhaust
        |> ProjectMove.resync_pending_folder(id)
        |> await_editor_move_event()

      assert {:awaiting_folder, ^ref_w, ^canon_w, {:ok, false, true}} =
               resync_attempt_1.agent_connection.pending_folder_resyncs[id]

      assert resync_attempt_1.agent_connection.restart_reconcile_retries[id] == 0

      resynced = await_editor_move_event(resync_attempt_1)
      assert resynced.agent_connection.pending_folder_resyncs == %{}
      assert resynced.agent_connection.restart_reconcile_retries == %{}
      assert {:ok, %{project_root: ^canon_w}} = Conversations.fetch(resynced, id)
      assert Project.root(resynced.interaction.project_server) == canon_w
      assert resynced.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               resynced.feedback.notifications
             ).items ==
               []

      # Ordering 2: Exhausted replacement reads BEFORE late worker outcome downgrades matching resync to :folder_only.
      id_2 = "session-late-watch-after-exhaust-#{System.unique_integer([:positive])}"
      {:scratch, dir_2} = scratch_2 = WorkingFolder.scratch(id_2)
      File.mkdir_p!(dir_2)
      File.write!(Path.join(dir_2, "proto.ex"), "defmodule ProtoLateWatchAfterExhaust do end")
      on_exit(fn -> File.rm_rf(dir_2) end)

      old_2 = spawn(fn -> blocking_session_loop(parent, scratch_2, :block_cwf_success) end)
      on_exit(fn -> send(old_2, :stop) end)

      target_2 = Path.join(outside_base, "late-watch-after-exhaust")
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted_2 =
        %{
          resynced
          | feedback: %{
              resynced.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> dispatch_editor_event(
          {:agent_event, old_2, {:move_to_project_requested, id_2, target_2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_2}}

      new_2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_2}, :nil_always) end)
      on_exit(fn -> send(new_2, :stop) end)

      exhausted_2 =
        in_flight_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert {:retired_executing, ^ref_2, ^target_2, true} =
               exhausted_2.agent_connection.pending_folder_resyncs[id_2]

      assert [%{title: exhausted_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_2.feedback.notifications
               ).items

      assert exhausted_title =~ "Could not confirm whether chat or scratch files moved to"

      # Non-matching request entry is NOT downgraded when another ref completes!
      unrelated_ref = make_ref()

      with_unrelated =
        EditorState.put_pending_folder_resync(
          exhausted_2,
          "other-session",
          {:retired_executing, unrelated_ref, target_2, true}
        )

      # Late worker completes, replacing the unknown card with a scratch-only awaiting-folder warning for id_2.
      send(old_2, :unblock_cwf)
      after_late_worker = await_editor_move_event(with_unrelated)

      assert after_late_worker.agent_connection.scratch_transfer_watches == %{}

      assert {:awaiting_folder, ^ref_2, ^canon_2, {:ok, false, true}} =
               after_late_worker.agent_connection.pending_folder_resyncs[id_2]

      assert [%{title: awaiting_title_2}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 after_late_worker.feedback.notifications
               ).items

      assert awaiting_title_2 =~ "Moved scratch files to"
      assert awaiting_title_2 =~ "chat folder is still unconfirmed"
      refute awaiting_title_2 =~ "Moved chat"

      assert {:retired_executing, ^unrelated_ref, ^target_2, true} =
               after_late_worker.agent_connection.pending_folder_resyncs["other-session"]

      assert after_late_worker.shell_runtime.state.notice.message =~ "Moved scratch files to"

      assert after_late_worker.shell_runtime.state.notice.message =~
               "chat folder is still unconfirmed"

      refute after_late_worker.shell_runtime.state.notice.message =~ "Moved chat"

      # Later successful folder resync updates Conversation/Project and promotes the notice to Moved chat!
      send(new_2, :recover_folder)

      done_2 =
        after_late_worker
        |> ProjectMove.resync_pending_folder(id_2)
        |> await_editor_move_event()

      assert done_2.agent_connection.pending_folder_resyncs[id_2] == nil
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done_2, id_2)
      assert Project.root(done_2.interaction.project_server) == canon_2
      refute done_2.shell_runtime.state.notice.message =~ "could not be confirmed"
      assert done_2.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_2.feedback.notifications).items ==
               []
    end

    test "request-scoped unresolved failure card is retired on folder resync success and replaced cleanly by definitive outcome",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-retire-card-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-retire-card-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoRetireCard do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, true) end)
      target_1 = Path.join(outside_base, "retire-card-target")
      File.mkdir_p!(Path.join(target_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)

      prompted =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
      assert_receive {:change_working_folder_blocked, _worker, {:project, ^canon_1}}
      Process.exit(old_s, :kill)
      after_exit = await_editor_move_event(in_flight)

      # Replace session with one that initially returns nil for working_folder and holds canon_1.
      new_s = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, :nil_always) end)
      on_exit(fn -> send(new_s, :stop) end)

      exhausted =
        after_exit
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert [%{title: unresolved_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted.feedback.notifications
               ).items

      assert unresolved_title =~ "Could not confirm whether chat or scratch files moved to"

      # Now folder resync succeeds (early_exit_scratch_checks is :unmoved -> definitive card replaces unresolved card).
      send(new_s, :recover_folder)

      resynced =
        exhausted
        |> ProjectMove.resync_pending_folder(id)
        |> await_editor_move_event()

      assert [%{title: definitive_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 resynced.feedback.notifications
               ).items

      refute definitive_title =~ "Could not confirm whether chat"
      assert definitive_title =~ "Moved chat to"
      assert definitive_title =~ "scratch files were not moved"

      # Second scenario: move_files? == false exhausted -> resync succeeds -> zero failure cards remain!
      id_nf = "session-retire-nofiles-#{System.unique_integer([:positive])}"
      {:scratch, dir_nf} = scratch_nf = WorkingFolder.scratch(id_nf)
      File.mkdir_p!(dir_nf)
      on_exit(fn -> File.rm_rf(dir_nf) end)

      old_nf = spawn(fn -> blocking_session_loop(parent, scratch_nf, true) end)
      target_nf = Path.join(outside_base, "retire-nofiles-target")
      File.mkdir_p!(Path.join(target_nf, ".git"))
      {:ok, canon_nf} = Minga.Project.Root.canonical_path(target_nf)

      in_flight_nf =
        %{
          resynced
          | feedback: %{
              resynced.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_nf, old_nf)
        |> ConversationWorkflow.open(id_nf)
        |> dispatch_editor_event(
          {:agent_event, old_nf, {:move_to_project_requested, id_nf, target_nf, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_nf, {:project, ^canon_nf}}
      Process.exit(old_nf, :kill)
      after_exit_nf = await_editor_move_event(in_flight_nf)

      new_nf = spawn(fn -> blocking_session_loop(parent, {:project, canon_nf}, :nil_always) end)
      on_exit(fn -> send(new_nf, :stop) end)

      exhausted_nf =
        after_exit_nf
        |> Conversations.update(id_nf, &Conversation.refresh_session_pid(&1, old_nf, new_nf))
        |> ProjectMove.session_restarted(id_nf, old_nf, new_nf, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert [%{title: nf_unresolved_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_nf.feedback.notifications
               ).items

      assert nf_unresolved_title =~ "Could not confirm whether chat moved to"

      send(new_nf, :recover_folder)

      resynced_nf =
        exhausted_nf
        |> ProjectMove.resync_pending_folder(id_nf)
        |> await_editor_move_event()

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               resynced_nf.feedback.notifications
             ).items == []

      assert resynced_nf.shell_runtime.state.notice.message =~ "Moved chat to"
    end

    test "background move settling while Home is displayed refuses when a retained tab buffer holds pending edits",
         %{tmp_dir: dir} do
      %{state: base_state, session_a: session_a, id_a: id_a, dir_a: dir_a} =
        setup_two_scratch_conversations(dir)

      File.mkdir_p!(dir_a)
      file = Path.join(dir_a, "pending.ex")
      File.write!(file, "defmodule Pending do end\n")
      live_buf = start_supervised!({BufferProcess, file_path: file})

      :ok =
        BufferProcess.apply_edit(
          live_buf,
          0,
          0,
          0,
          0,
          "# edited\n",
          Minga.Buffer.EditSource.minga(id_a, "call-home-1")
        )

      # Also include a dead buffer pid before live_buf in the tab snapshot to ensure per-buffer :exit catching.
      dead_buf = spawn(fn -> :ok end)
      dead_ref = Process.monitor(dead_buf)
      assert_receive {:DOWN, ^dead_ref, :process, ^dead_buf, _}

      buffers = %Buffers{active: live_buf, list: [dead_buf, live_buf], active_index: 1}

      with_buf = %{
        base_state
        | workspace: SessionState.activate_buffer(base_state.workspace, buffers)
      }

      tab_bar =
        Tab.new_file(1, "pending.ex")
        |> TabBar.new()
        |> TabBar.update_context(1, TabContext.snapshot(with_buf.workspace))

      shell = TraditionalState.install_tab_bar(with_buf.shell_runtime.state, tab_bar)

      tabbed = %{
        with_buf
        | shell_runtime: Runtime.install_traditional_state(with_buf.shell_runtime, shell)
      }

      home_state =
        tabbed
        |> TabWorkflow.leave_to_home()
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :thinking}})
        |> dispatch_editor_event(
          {:agent_event, session_a,
           {:move_to_project_requested, id_a, Path.join(dir, "new-dest"), true}}
        )

      assert home_state.workspace.buffers.list == []
      assert live_buf in MingaEditor.Handlers.BufferRegistry.buffer_inventory(home_state)
      refute ProjectMove.unreviewed_edits?(home_state, id_a)

      settled =
        home_state
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert ProjectMove.pending_tool_moves(settled) == %{}

      assert settled.shell_runtime.state.notice.message =~
               "Keep or reject pending changes in"
    end

    test "async restart retry exhaustion and stranded queued move notices schedule a render without a pre-existing timer",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-render-exhaust-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-render-exhaust-#{System.unique_integer([:positive])}"
      {:scratch, dir_r} = scratch_r = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_r)
      on_exit(fn -> File.rm_rf(dir_r) end)

      old_r = spawn(fn -> blocking_session_loop(parent, scratch_r, true) end)
      target_r = Path.join(outside_base, "render-exhaust-target")
      File.mkdir_p!(Path.join(target_r, ".git"))
      {:ok, canon_r} = Minga.Project.Root.canonical_path(target_r)

      in_flight =
        base_state
        |> attach_session(id, old_r)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_r, {:move_to_project_requested, id, target_r, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_r, {:project, ^canon_r}}
      Process.exit(old_r, :kill)
      after_exit = await_editor_move_event(in_flight)

      new_r = spawn(fn -> blocking_session_loop(parent, {:project, canon_r}, :nil_always) end)
      on_exit(fn -> send(new_r, :stop) end)

      restarted =
        after_exit
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_r, new_r))
        |> ProjectMove.session_restarted(id, old_r, new_r, max_reconcile_retries: 0)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^new_r, nil, _, _, _, _}} =
                       exhaust_event

      gui_state = %{
        restarted
        | frontend: %{restarted.frontend | backend: :gui},
          render: %{restarted.render | render_correlation: RenderCorrelation.new()}
      }

      refute RenderCorrelation.scheduled?(gui_state.render.render_correlation)

      exhausted = dispatch_editor_event(gui_state, exhaust_event)
      assert RenderCorrelation.scheduled?(exhausted.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      # Also verify stranded queued move notice when folder read succeeds but status read exhausts.
      id_q = "session-render-stranded-#{System.unique_integer([:positive])}"
      {:scratch, dir_q} = scratch_q = WorkingFolder.scratch(id_q)
      File.mkdir_p!(dir_q)
      on_exit(fn -> File.rm_rf(dir_q) end)

      old_q = spawn(fn -> blocking_session_loop(parent, scratch_q, false) end)
      on_exit(fn -> send(old_q, :stop) end)

      new_q =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_r}, :status_nil_always) end)

      on_exit(fn -> send(new_q, :stop) end)

      queued_state =
        %{
          exhausted
          | frontend: %{exhausted.frontend | backend: :gui},
            render: %{exhausted.render | render_correlation: RenderCorrelation.new()}
        }
        |> attach_session(id_q, old_q)
        |> dispatch_editor_event({:agent_event, old_q, {:display_status_changed, :thinking}})
        |> dispatch_editor_event(
          {:agent_event, old_q, {:move_to_project_requested, id_q, target_r, false}}
        )
        |> Conversations.update(id_q, &Conversation.refresh_session_pid(&1, old_q, new_q))
        |> ProjectMove.session_restarted(id_q, old_q, new_q, max_reconcile_retries: 0)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_q, ^new_q, {:project, ^canon_r}, nil, _,
                       _, _}} =
                       stranded_event

      # Drain any debounced_render from earlier step and reset correlation cleanly.
      receive do
        {:debounced_render, _} -> :ok
      after
        0 -> :ok
      end

      quiet_state = %{
        queued_state
        | render: %{queued_state.render | render_correlation: RenderCorrelation.new()}
      }

      refute RenderCorrelation.scheduled?(quiet_state.render.render_correlation)
      stranded = dispatch_editor_event(quiet_state, stranded_event)
      assert RenderCorrelation.scheduled?(stranded.render.render_correlation)
      assert_receive {:debounced_render, _identity}
      assert stranded.shell_runtime.state.notice.message =~ "queued move was not run"
    end

    test "stopped replacement chat after exhausted restart reads publishes a terminal failure card instead of clearing the unresolved warning",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-stop-after-exhaust-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Leave scratch files behind ("n") -> exhausted -> stop replacement chat.
      id_a = "session-stop-exhaust-nofiles-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      File.mkdir_p!(dir_a)
      File.write!(Path.join(dir_a, "proto.ex"), "defmodule ProtoStopNoFiles do end")
      on_exit(fn -> File.rm_rf(dir_a) end)

      old_a = spawn(fn -> blocking_session_loop(parent, scratch_a, true) end)
      target_a = Path.join(outside_base, "stop-exhaust-nofiles")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      prompted_a =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_a, old_a)
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, old_a, {:move_to_project_requested, id_a, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_a), ctx_a)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}
      Process.exit(old_a, :kill)
      after_exit_a = await_editor_move_event(in_flight_a)

      new_a = spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, :nil_always) end)
      on_exit(fn -> send(new_a, :stop) end)

      exhausted_a =
        after_exit_a
        |> Conversations.update(id_a, &Conversation.refresh_session_pid(&1, old_a, new_a))
        |> ProjectMove.session_restarted(id_a, old_a, new_a, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert {:retired_executing, _ref_a, ^target_a, false} =
               exhausted_a.agent_connection.pending_folder_resyncs[id_a]

      gui_a = %{
        exhausted_a
        | frontend: %{exhausted_a.frontend | backend: :gui},
          render: %{exhausted_a.render | render_correlation: RenderCorrelation.new()}
      }

      stopped_a =
        dispatch_editor_event(
          gui_a,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_a, pid: new_a, reason: :normal}}
        )

      assert stopped_a.agent_connection.pending_folder_resyncs == %{}
      assert RenderCorrelation.scheduled?(stopped_a.render.render_correlation)
      assert_receive {:debounced_render, _identity}

      assert [%{title: title_a}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_a.feedback.notifications
               ).items

      assert title_a =~
               "Could not confirm whether chat moved to #{Project.collapse_home(target_a)}"

      assert title_a =~ "before the chat session ended"

      # 2. Executing scratch transfer (:pending watch, no early check) -> exhausted -> stop replacement chat.
      id_b = "session-stop-exhaust-watch-#{System.unique_integer([:positive])}"
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)
      File.mkdir_p!(dir_b)
      File.write!(Path.join(dir_b, "proto.ex"), "defmodule ProtoStopWatch do end")
      on_exit(fn -> File.rm_rf(dir_b) end)

      old_b = spawn(fn -> blocking_session_loop(parent, scratch_b, :block_cwf_success) end)
      on_exit(fn -> send(old_b, :stop) end)
      target_b = Path.join(outside_base, "stop-exhaust-watch")
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      prompted_b =
        %{
          stopped_a
          | feedback: %{
              stopped_a.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b, old_b)
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, old_b, {:move_to_project_requested, id_b, target_b, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      in_flight_b = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)
      assert_receive {:change_working_folder_blocked, _worker_b, {:project, ^canon_b}}

      new_b = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(new_b, :stop) end)

      exhausted_b =
        in_flight_b
        |> Conversations.update(id_b, &Conversation.refresh_session_pid(&1, old_b, new_b))
        |> ProjectMove.session_restarted(id_b, old_b, new_b, max_reconcile_retries: 0)
        |> await_editor_move_event()

      stopped_b =
        dispatch_editor_event(
          exhausted_b,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b, pid: new_b, reason: :normal}}
        )

      assert [%{title: title_b}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b.feedback.notifications
               ).items

      assert title_b =~
               "Could not confirm whether chat or scratch files moved to #{Project.collapse_home(target_b)}"

      assert title_b =~ "before the chat session ended"

      # Late worker success after stop retires the stop warning card completely!
      send(old_b, :unblock_cwf)
      done_b = await_editor_move_event(stopped_b)

      assert File.exists?(Path.join(canon_b, "proto.ex"))
      assert done_b.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_b.feedback.notifications).items ==
               []

      # 2b. Late worker failure after stop replaces the stop warning card with the actual error card!
      id_b2 = "session-stop-exhaust-watch-fail-#{System.unique_integer([:positive])}"
      {:scratch, dir_b2} = scratch_b2 = WorkingFolder.scratch(id_b2)
      File.mkdir_p!(dir_b2)
      File.write!(Path.join(dir_b2, "proto.ex"), "defmodule ProtoStopWatchFail do end")
      on_exit(fn -> File.rm_rf(dir_b2) end)

      old_b2 =
        spawn(fn -> blocking_session_loop(parent, scratch_b2, :commit_then_collide_and_block) end)

      on_exit(fn -> send(old_b2, :stop) end)
      target_b2 = Path.join(outside_base, "stop-exhaust-watch-fail")
      File.mkdir_p!(Path.join(target_b2, ".git"))
      {:ok, canon_b2} = Minga.Project.Root.canonical_path(target_b2)

      prompted_b2 =
        %{
          done_b
          | feedback: %{
              done_b.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b2, old_b2)
        |> ConversationWorkflow.open(id_b2)
        |> dispatch_editor_event(
          {:agent_event, old_b2, {:move_to_project_requested, id_b2, target_b2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b2}}} =
               prompted_b2.shell_runtime.state.modal

      in_flight_b2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b2), ctx_b2)
      assert_receive {:change_working_folder_blocked, _worker_b2, {:project, ^canon_b2}}

      new_b2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b2}, :nil_always) end)
      on_exit(fn -> send(new_b2, :stop) end)

      exhausted_b2 =
        in_flight_b2
        |> Conversations.update(id_b2, &Conversation.refresh_session_pid(&1, old_b2, new_b2))
        |> ProjectMove.session_restarted(id_b2, old_b2, new_b2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      stopped_b2 =
        dispatch_editor_event(
          exhausted_b2,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b2, pid: new_b2, reason: :normal}}
        )

      assert [%{title: stop_fail_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b2.feedback.notifications
               ).items

      assert stop_fail_title =~ "Could not confirm whether chat or scratch files moved to"

      send(old_b2, :unblock_cwf)
      failed_after_stop = await_editor_move_event(stopped_b2)

      assert [%{title: post_stop_title, body: post_stop_body}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 failed_after_stop.feedback.notifications
               ).items

      refute post_stop_title =~ "Could not confirm"
      assert post_stop_title =~ "Moved chat to"
      assert post_stop_body =~ "already exists"

      # 2c. Pending watch stop BEFORE exhaustion also uses request-scoped id and clears on late success!
      id_b3 = "session-stop-direct-watch-#{System.unique_integer([:positive])}"
      {:scratch, dir_b3} = scratch_b3 = WorkingFolder.scratch(id_b3)
      File.mkdir_p!(dir_b3)
      File.write!(Path.join(dir_b3, "proto.ex"), "defmodule ProtoStopDirectWatch do end")
      on_exit(fn -> File.rm_rf(dir_b3) end)

      old_b3 = spawn(fn -> blocking_session_loop(parent, scratch_b3, :block_cwf_success) end)
      on_exit(fn -> send(old_b3, :stop) end)
      target_b3 = Path.join(outside_base, "stop-direct-watch")
      File.mkdir_p!(Path.join(target_b3, ".git"))
      {:ok, canon_b3} = Minga.Project.Root.canonical_path(target_b3)

      prompted_b3 =
        %{
          failed_after_stop
          | feedback: %{
              failed_after_stop.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b3, old_b3)
        |> ConversationWorkflow.open(id_b3)
        |> dispatch_editor_event(
          {:agent_event, old_b3, {:move_to_project_requested, id_b3, target_b3, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b3}}} =
               prompted_b3.shell_runtime.state.modal

      in_flight_b3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b3), ctx_b3)
      assert_receive {:change_working_folder_blocked, _worker_b3, {:project, ^canon_b3}}

      new_b3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b3}, false) end)
      on_exit(fn -> send(new_b3, :stop) end)

      # Restart reconciles folder cleanly while scratch transfer watch stays :pending, then replacement stops.
      reconciled_b3 =
        in_flight_b3
        |> Conversations.update(id_b3, &Conversation.refresh_session_pid(&1, old_b3, new_b3))
        |> ProjectMove.session_restarted(id_b3, old_b3, new_b3)
        |> await_editor_move_event()

      stopped_b3 =
        dispatch_editor_event(
          reconciled_b3,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b3, pid: new_b3, reason: :normal}}
        )

      assert [%{title: direct_stop_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b3.feedback.notifications
               ).items

      assert direct_stop_title =~ "Could not confirm scratch file transfer for"

      send(old_b3, :unblock_cwf)
      done_b3 = await_editor_move_event(stopped_b3)

      assert File.exists?(Path.join(canon_b3, "proto.ex"))

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_b3.feedback.notifications).items ==
               []

      # 2d. Replacement stops BEFORE its first folder read returns while original worker is still running!
      id_b4 = "session-stop-before-first-read-#{System.unique_integer([:positive])}"
      {:scratch, dir_b4} = scratch_b4 = WorkingFolder.scratch(id_b4)
      File.mkdir_p!(dir_b4)
      File.write!(Path.join(dir_b4, "proto.ex"), "defmodule ProtoStopBeforeRead do end")
      on_exit(fn -> File.rm_rf(dir_b4) end)

      old_b4 = spawn(fn -> blocking_session_loop(parent, scratch_b4, :block_cwf_success) end)
      on_exit(fn -> send(old_b4, :stop) end)
      target_b4 = Path.join(outside_base, "stop-before-first-read")
      File.mkdir_p!(Path.join(target_b4, ".git"))
      {:ok, canon_b4} = Minga.Project.Root.canonical_path(target_b4)

      prompted_b4 =
        %{
          done_b3
          | feedback: %{
              done_b3.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b4, old_b4)
        |> ConversationWorkflow.open(id_b4)
        |> dispatch_editor_event(
          {:agent_event, old_b4, {:move_to_project_requested, id_b4, target_b4, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b4}}} =
               prompted_b4.shell_runtime.state.modal

      in_flight_b4 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b4), ctx_b4)
      assert_receive {:change_working_folder_blocked, _worker_b4, {:project, ^canon_b4}}

      new_b4 = spawn(fn -> blocking_session_loop(parent, scratch_b4, :block_reconcile_read) end)
      on_exit(fn -> send(new_b4, :stop) end)

      restarting_b4 =
        in_flight_b4
        |> Conversations.update(id_b4, &Conversation.refresh_session_pid(&1, old_b4, new_b4))
        |> ProjectMove.session_restarted(id_b4, old_b4, new_b4)

      assert_receive {:working_folder_blocked, _rec_b4}

      # Stop replacement BEFORE its first working_folder read returns!
      stopped_b4 =
        dispatch_editor_event(
          restarting_b4,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b4, pid: new_b4, reason: :normal}}
        )

      assert stopped_b4.shell_runtime.state.notice.message =~
               "Could not confirm whether chat or scratch files moved to #{Project.collapse_home(target_b4)}"

      assert [%{title: before_read_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b4.feedback.notifications
               ).items

      assert before_read_title =~
               "Could not confirm whether chat or scratch files moved to #{Project.collapse_home(target_b4)}"

      # Late worker outcome retires that correlated warning cleanly on success!
      send(old_b4, :unblock_cwf)
      done_b4 = await_editor_move_event(stopped_b4)

      assert File.exists?(Path.join(canon_b4, "proto.ex"))
      assert done_b4.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_b4.feedback.notifications).items ==
               []

      # 2e. Chat-only move ("n", move_files?: false): replacement stops during first read, old worker confirms success!
      id_b5 = "session-stop-chat-only-watch-ok-#{System.unique_integer([:positive])}"
      {:scratch, dir_b5} = scratch_b5 = WorkingFolder.scratch(id_b5)
      File.mkdir_p!(dir_b5)
      File.write!(Path.join(dir_b5, "proto.ex"), "defmodule ProtoStopChatOnlyOk do end")
      on_exit(fn -> File.rm_rf(dir_b5) end)

      old_b5 = spawn(fn -> blocking_session_loop(parent, scratch_b5, :block_cwf_success) end)
      on_exit(fn -> send(old_b5, :stop) end)
      target_b5 = Path.join(outside_base, "stop-chat-only-ok")
      File.mkdir_p!(Path.join(target_b5, ".git"))
      {:ok, canon_b5} = Minga.Project.Root.canonical_path(target_b5)

      prompted_b5 =
        %{
          done_b4
          | feedback: %{
              done_b4.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b5, old_b5)
        |> ConversationWorkflow.open(id_b5)
        |> dispatch_editor_event(
          {:agent_event, old_b5, {:move_to_project_requested, id_b5, target_b5, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b5}}} =
               prompted_b5.shell_runtime.state.modal

      in_flight_b5 = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_b5), ctx_b5)
      assert_receive {:change_working_folder_blocked, _worker_b5, {:project, ^canon_b5}}

      new_b5 = spawn(fn -> blocking_session_loop(parent, scratch_b5, :block_reconcile_read) end)
      on_exit(fn -> send(new_b5, :stop) end)

      restarting_b5 =
        in_flight_b5
        |> Conversations.update(id_b5, &Conversation.refresh_session_pid(&1, old_b5, new_b5))
        |> ProjectMove.session_restarted(id_b5, old_b5, new_b5)

      assert_receive {:working_folder_blocked, _rec_b5}

      stopped_b5 =
        dispatch_editor_event(
          restarting_b5,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b5, pid: new_b5, reason: :normal}}
        )

      assert [%{title: chat_only_stop_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b5.feedback.notifications
               ).items

      assert chat_only_stop_title =~
               "Could not confirm whether chat moved to #{Project.collapse_home(target_b5)}"

      # Old worker confirms chat-only move success -> warning retires and folder updates cleanly!
      send(old_b5, :unblock_cwf)
      done_b5 = await_editor_move_event(stopped_b5)

      assert {:ok, %{project_root: ^canon_b5}} = Conversations.fetch(done_b5, id_b5)
      assert canon_b5 in Project.known_projects(done_b5.interaction.project_server)
      assert File.exists?(Path.join(dir_b5, "proto.ex"))
      assert done_b5.shell_runtime.state.notice.message =~ "Moved chat to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_b5.feedback.notifications).items ==
               []

      # 2f. Chat-only move ("n"): replacement stops during first read and worker fails.
      id_b6 = "session-stop-chat-only-watch-fail-#{System.unique_integer([:positive])}"
      {:scratch, dir_b6} = scratch_b6 = WorkingFolder.scratch(id_b6)
      File.mkdir_p!(dir_b6)
      on_exit(fn -> File.rm_rf(dir_b6) end)

      old_b6 = spawn(fn -> blocking_session_loop(parent, scratch_b6, :block_cwf_success) end)
      on_exit(fn -> send(old_b6, :stop) end)
      target_b6 = Path.join(outside_base, "stop-chat-only-fail")
      File.mkdir_p!(Path.join(target_b6, ".git"))
      {:ok, canon_b6} = Minga.Project.Root.canonical_path(target_b6)

      in_flight_b6 =
        %{
          done_b5
          | feedback: %{
              done_b5.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b6, old_b6)
        |> ConversationWorkflow.open(id_b6)
        |> dispatch_editor_event(
          {:agent_event, old_b6, {:move_to_project_requested, id_b6, target_b6, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, worker_b6, {:project, ^canon_b6}}
      {ref_b6, _epoch_b6} = Map.fetch!(in_flight_b6.agent_connection.project_move_requests, id_b6)

      new_b6 = spawn(fn -> blocking_session_loop(parent, scratch_b6, :block_reconcile_read) end)
      on_exit(fn -> send(new_b6, :stop) end)

      restarting_b6 =
        in_flight_b6
        |> Conversations.update(id_b6, &Conversation.refresh_session_pid(&1, old_b6, new_b6))
        |> ProjectMove.session_restarted(id_b6, old_b6, new_b6)

      assert_receive {:working_folder_blocked, _rec_b6}

      {_ref, ^id_b6, mon_b6, _src, ^target_b6, :pending} =
        {ref_b6, id_b6, elem(restarting_b6.agent_connection.scratch_transfer_watches[ref_b6], 1),
         nil, target_b6, :pending}

      stopped_b6 =
        dispatch_editor_event(
          restarting_b6,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_b6, pid: new_b6, reason: :normal}}
        )

      assert [%{title: chat_only_fail_stop_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_b6.feedback.notifications
               ).items

      assert chat_only_fail_stop_title =~ "Could not confirm whether chat moved to"

      Process.exit(worker_b6, :kill)
      assert_receive {:DOWN, ^mon_b6, :process, ^worker_b6, :killed} = down_b6
      {:noreply, failed_b6} = MingaEditor.handle_info(down_b6, stopped_b6)

      assert [%{title: chat_only_failed_title, body: chat_only_failed_body}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 failed_b6.feedback.notifications
               ).items

      refute chat_only_failed_title =~ "Could not confirm"

      assert chat_only_failed_title =~
               "Move to #{Project.collapse_home(target_b6)} did not complete"

      assert chat_only_failed_body =~ "worker failed"

      # 3. :unmoved early check + exhausted resync -> stop replacement chat combines both in one card.
      id_c = "session-stop-exhaust-unmoved-#{System.unique_integer([:positive])}"
      {:scratch, dir_c} = scratch_c = WorkingFolder.scratch(id_c)
      File.mkdir_p!(dir_c)
      File.write!(Path.join(dir_c, "proto.ex"), "defmodule ProtoStopUnmoved do end")
      on_exit(fn -> File.rm_rf(dir_c) end)

      old_c = spawn(fn -> blocking_session_loop(parent, scratch_c, true) end)
      target_c = Path.join(outside_base, "stop-exhaust-unmoved")
      File.mkdir_p!(Path.join(target_c, ".git"))
      {:ok, canon_c} = Minga.Project.Root.canonical_path(target_c)

      prompted_c =
        %{
          failed_b6
          | feedback: %{
              failed_b6.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_c, old_c)
        |> ConversationWorkflow.open(id_c)
        |> dispatch_editor_event(
          {:agent_event, old_c, {:move_to_project_requested, id_c, target_c, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_c}}} =
               prompted_c.shell_runtime.state.modal

      in_flight_c = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_c), ctx_c)
      assert_receive {:change_working_folder_blocked, _worker_c, {:project, ^canon_c}}
      Process.exit(old_c, :kill)
      after_exit_c = await_editor_move_event(in_flight_c)

      new_c = spawn(fn -> blocking_session_loop(parent, {:project, canon_c}, :nil_always) end)
      on_exit(fn -> send(new_c, :stop) end)

      exhausted_c =
        after_exit_c
        |> Conversations.update(id_c, &Conversation.refresh_session_pid(&1, old_c, new_c))
        |> ProjectMove.session_restarted(id_c, old_c, new_c, max_reconcile_retries: 0)
        |> await_editor_move_event()

      stopped_c =
        dispatch_editor_event(
          exhausted_c,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_c, pid: new_c, reason: :normal}}
        )

      assert [%{title: title_c}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_c.feedback.notifications
               ).items

      assert title_c =~
               "Could not confirm whether chat moved to #{Project.collapse_home(target_c)}"

      assert title_c =~ "before the chat session ended"
      assert title_c =~ "scratch files were not moved"
    end

    test "displacing a previous folder-only resync warning retires its unresolved card on replacement restart and direct success",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-displace-resync-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # Move 1 (folder-only, move_files?: false) exhausts restart reads -> unresolved card for target_1.
      id_1 = "session-displace-direct-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, true) end)
      target_1 = Path.join(outside_base, "displace-first")
      target_2 = Path.join(outside_base, "displace-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      in_flight_1 =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}
      Process.exit(old_1, :kill)
      after_exit_1 = await_editor_move_event(in_flight_1)

      new_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, :nil_always) end)
      on_exit(fn -> send(new_1, :stop) end)

      exhausted_1 =
        after_exit_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert {:retired_executing, ref_1, ^target_1, false} =
               exhausted_1.agent_connection.pending_folder_resyncs[id_1]

      assert [%{title: first_card}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_1.feedback.notifications
               ).items

      assert first_card =~ Project.collapse_home(target_1)

      # Case A: Move 2 starts, blocks, then restarts (reconcile_in_flight_on_restart must preserve ref_1 correlation!).
      send(new_1, :rearm_block)

      in_flight_2 =
        exhausted_1
        |> dispatch_editor_event(
          {:agent_event, new_1, {:move_to_project_requested, id_1, target_2, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_2}}

      new_2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_2}, :nil_always) end)
      on_exit(fn -> send(new_2, :stop) end)

      restarted_2 =
        in_flight_2
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, new_1, new_2))
        |> ProjectMove.session_restarted(id_1, new_1, new_2, max_reconcile_retries: 0)

      # Before reconcile_2 returns, ref_1 is preserved so exhaustion or success can still retire/replace it.
      assert {:retired_executing, ^ref_1, ^target_1, false} =
               restarted_2.agent_connection.pending_folder_resyncs[id_1]

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_1, ^new_2, nil, _, _, _, _}} =
                       exhaust_2_event

      # Case A1 (branched): Move 2 also exhausts -> ref_1 card for target_1 is retired and replaced by target_2!
      exhausted_2 = dispatch_editor_event(restarted_2, exhaust_2_event)

      assert {:retired_executing, ref_2, ^target_2, false} =
               exhausted_2.agent_connection.pending_folder_resyncs[id_1]

      assert ref_2 != ref_1

      assert [%{title: replaced_card}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_2.feedback.notifications
               ).items

      refute replaced_card =~ Project.collapse_home(target_1)
      assert replaced_card =~ Project.collapse_home(target_2)

      # Case A2 (branched): Move 2's restart reconcile succeeds -> ref_1 card is retired with zero cards left!
      send(new_2, :recover_folder)
      {gen_s, gen_f} = EditorState.conversation_event_generations(restarted_2, id_1)

      done_restart_2 =
        restarted_2
        |> dispatch_editor_event(
          {:project_move_event,
           {:session_restarted_reconciled, id_1, new_2, {:project, canon_2}, :idle, gen_s, gen_f,
            restarted_2.agent_connection.restart_reconcile_tokens[id_1]}}
        )

      assert done_restart_2.agent_connection.pending_folder_resyncs == %{}

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               done_restart_2.feedback.notifications
             ).items == []

      # Case B: Move 1 exhausts -> Move 3 succeeds directly -> ref_1 card is retired cleanly!
      id_3 = "session-displace-normal-success-#{System.unique_integer([:positive])}"
      {:scratch, dir_3} = scratch_3 = WorkingFolder.scratch(id_3)
      File.mkdir_p!(dir_3)
      on_exit(fn -> File.rm_rf(dir_3) end)

      old_3 = spawn(fn -> blocking_session_loop(parent, scratch_3, true) end)

      in_flight_3 =
        %{
          done_restart_2
          | feedback: %{
              done_restart_2.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> dispatch_editor_event(
          {:agent_event, old_3, {:move_to_project_requested, id_3, target_1, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_3, {:project, ^canon_1}}
      Process.exit(old_3, :kill)
      after_exit_3 = await_editor_move_event(in_flight_3)

      new_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, :nil_always) end)
      on_exit(fn -> send(new_3, :stop) end)

      exhausted_3 =
        after_exit_3
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, new_3))
        |> ProjectMove.session_restarted(id_3, old_3, new_3, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert [%{title: card_3}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_3.feedback.notifications
               ).items

      assert card_3 =~ Project.collapse_home(target_1)

      send(new_3, :recover_folder)

      done_3 =
        exhausted_3
        |> dispatch_editor_event(
          {:agent_event, new_3, {:move_to_project_requested, id_3, target_2, false}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert done_3.agent_connection.pending_folder_resyncs[id_3] == nil

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_3.feedback.notifications).items ==
               []

      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done_3, id_3)
    end

    test "stopped background conversation with a retained scratch confirmation schedules a render and persists a failure card",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        session_a: session_a,
        id_a: id_a,
        id_b: id_b
      } =
        setup_two_scratch_conversations(dir,
          files_a: [{"proto.ex", "defmodule ProtoBgStop do end"}]
        )

      target_a = Path.join(dir, "bg-stop-confirm")

      # Retain scratch confirmation for A while viewing B.
      retained_bg =
        base_state
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> ConversationWorkflow.open(id_b)
        |> await_editor_move_event()

      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(retained_bg), id_a)

      gui_state = %{
        retained_bg
        | frontend: %{retained_bg.frontend | backend: :gui},
          feedback: %{
            retained_bg.feedback
            | notifications: MingaEditor.UI.NotificationCenter.new()
          }
      }

      stopped =
        dispatch_editor_event(
          gui_state,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_a, pid: session_a, reason: :normal}}
        )

      assert ProjectMove.pending_scratch_confirmations(stopped) == %{}
      assert RenderCorrelation.scheduled?(stopped.render.render_correlation)
      assert_receive {:debounced_render, _identity}
      assert stopped.shell_runtime.state.notice.message =~ "the chat session ended"

      assert [card] = stopped.feedback.notifications.items
      assert card.repeat_count == 1
      assert card.title =~ "Could not confirm scratch move to"
      assert card.title =~ Project.collapse_home(target_a)
      assert card.body =~ "the chat session ended"

      ui = MingaEditor.RenderModel.UI.NotificationsBuilder.build(stopped.feedback.notifications)
      assert [%{title: ui_title, body: ui_body}] = ui.items
      assert ui_title =~ "Could not confirm scratch move to"
      assert ui_body =~ "the chat session ended"
    end

    test "defers scratch confirmation while editing prompt mode is active and resumes once closed",
         %{tmp_dir: dir} do
      %{
        state: base_state,
        session_a: session_a,
        id_a: id_a
      } =
        setup_two_scratch_conversations(dir,
          files_a: [{"proto.ex", "defmodule ProtoDeletePrompt do end"}]
        )

      target_a = Path.join(dir, "defer-editing-prompt")

      delete_confirm_state = %{
        base_state
        | workspace:
            SessionState.transition_mode(
              base_state.workspace,
              :delete_confirm,
              Minga.Mode.DeleteConfirmState.new(
                Path.join(dir, "victim.ex"),
                "victim.ex",
                false,
                {1, 0, 123, :regular}
              )
            )
      }

      deferred =
        delete_confirm_state
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, session_a, {:move_to_project_requested, id_a, target_a, true}}
        )
        |> dispatch_editor_event({:agent_event, session_a, {:display_status_changed, :idle}})
        |> await_editor_move_event()

      assert deferred.workspace.editing.mode == :delete_confirm
      assert deferred.shell_runtime.state.modal == :none
      assert Map.has_key?(ProjectMove.pending_scratch_confirmations(deferred), id_a)
      assert deferred.shell_runtime.state.notice.message =~ "resolve the active prompt first"

      # Cancelling delete confirmation via normal input resumes MoveToProjectConfirm.
      resumed = Router.dispatch(deferred, ?n, 0)
      assert resumed.workspace.editing.mode == :normal

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               resumed.shell_runtime.state.modal

      assert ctx.pending.session_id == id_a
      assert elem(ctx.pending.target, 1) == target_a

      # Also verify :substitute_confirm defers resumption when active.
      sub_state = %{
        deferred
        | workspace:
            SessionState.transition_mode(
              deferred.workspace,
              :substitute_confirm,
              Minga.Mode.SubstituteConfirmState.new(
                [Minga.Editing.Search.Match.new(0, 0, 3)],
                "foo",
                "bar",
                "foo",
                self(),
                0
              )
            )
      }

      still_deferred = ProjectMove.resume_pending_confirm(sub_state, notify_if_blocked?: true)
      assert still_deferred.shell_runtime.state.modal == :none

      assert still_deferred.shell_runtime.state.notice.message =~
               "resolve the active prompt first"
    end

    test "chat-only move does not report scratch file transfer wording when stopping after first read or exhausting reads",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-chat-only-wording-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Chat-only move stops after first folder read succeeds on replacement.
      id_a = "session-chat-only-stop-watch-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      File.mkdir_p!(dir_a)
      File.write!(Path.join(dir_a, "proto.ex"), "defmodule ProtoChatOnlyStop do end")
      on_exit(fn -> File.rm_rf(dir_a) end)

      old_a = spawn(fn -> blocking_session_loop(parent, scratch_a, :block_cwf_success) end)
      on_exit(fn -> send(old_a, :stop) end)
      target_a = Path.join(outside_base, "chat-only-stop")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      prompted_a =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_a, old_a)
        |> ConversationWorkflow.open(id_a)
        |> dispatch_editor_event(
          {:agent_event, old_a, {:move_to_project_requested, id_a, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_a), ctx_a)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}

      # Replacement starts still in Scratch so the chat-only watch stays pending across the first read.
      new_a =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: dir_a]
        )

      reconciled_a =
        in_flight_a
        |> Conversations.update(id_a, &Conversation.refresh_session_pid(&1, old_a, new_a))
        |> ProjectMove.session_restarted(id_a, old_a, new_a)
        |> await_editor_move_event()

      stopped_a =
        dispatch_editor_event(
          reconciled_a,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_a, pid: new_a, reason: :normal}}
        )

      assert stopped_a.shell_runtime.state.notice.message ==
               "Could not confirm move to #{Project.collapse_home(target_a)}: the chat session ended."

      assert [%{title: stop_card_title, body: stop_card_body}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_a.feedback.notifications
               ).items

      assert stop_card_title == "Could not confirm move to #{Project.collapse_home(target_a)}"
      assert stop_card_body == "the chat session ended."
      refute String.downcase(stop_card_title) =~ "scratch"
      refute String.downcase(stop_card_body) =~ "scratch"

      send(old_a, :unblock_cwf)
      _cleanup_a = await_editor_move_event(stopped_a)

      # 2. Chat-only move whose old worker fails before replacement reads exhaust.
      id_b = "session-chat-only-exhaust-#{System.unique_integer([:positive])}"
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)
      File.mkdir_p!(dir_b)
      File.write!(Path.join(dir_b, "proto.ex"), "defmodule ProtoChatOnlyExhaust do end")
      on_exit(fn -> File.rm_rf(dir_b) end)

      old_b = spawn(fn -> blocking_session_loop(parent, scratch_b, :block_cwf_success) end)
      on_exit(fn -> send(old_b, :stop) end)
      target_b = Path.join(outside_base, "chat-only-exhaust")
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      prompted_b =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_b, old_b)
        |> ConversationWorkflow.open(id_b)
        |> dispatch_editor_event(
          {:agent_event, old_b, {:move_to_project_requested, id_b, target_b, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      in_flight_b = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_b), ctx_b)
      assert_receive {:change_working_folder_blocked, _worker_b, {:project, ^canon_b}}

      new_b = spawn(fn -> blocking_session_loop(parent, scratch_b, :nil_always) end)
      on_exit(fn -> send(new_b, :stop) end)

      restarting_b =
        in_flight_b
        |> Conversations.update(id_b, &Conversation.refresh_session_pid(&1, old_b, new_b))
        |> ProjectMove.session_restarted(id_b, old_b, new_b, max_reconcile_retries: 0)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_b, ^new_b, nil, _, _, _, _}} =
                       exhaust_event_b

      # Kill old_b so its worker resolves with an error while restart_pending is still held.
      Process.exit(old_b, :kill)
      after_worker_b = await_editor_move_event(restarting_b)
      exhausted_b = dispatch_editor_event(after_worker_b, exhaust_event_b)

      assert exhausted_b.shell_runtime.state.notice.message =~
               "Move to #{Project.collapse_home(target_b)} did not complete:"

      refute String.downcase(exhausted_b.shell_runtime.state.notice.message) =~ "scratch"

      assert [%{title: exhaust_card_title, body: exhaust_card_body}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_b.feedback.notifications
               ).items

      assert exhaust_card_title == "Move to #{Project.collapse_home(target_b)} did not complete"

      assert exhaust_card_body ==
               "Could not confirm whether the chat finished moving (:killed). Check the current folder before retrying."

      refute String.downcase(exhaust_card_title) =~ "scratch"
      refute String.downcase(exhaust_card_body) =~ "scratch"
    end

    test "late success from old worker after replacement committed a newer move and stopped reports outcome without overwriting recorded project",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-late-watch-stale-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id_1 = "session-late-watch-stale-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoLateStale do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, :block_cwf_success) end)
      on_exit(fn -> send(old_1, :stop) end)

      target_1 = Path.join(outside_base, "late-watch-first")
      target_2 = Path.join(outside_base, "late-watch-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      # Move 1 starts on old_1 (accepting scratch transfer) and blocks inside change_working_folder.
      prompted_1 =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      # old_1 restarts to new_1 (still in Scratch); Move 1 watch stays pending.
      new_1 =
        start_session(
          session_id: id_1,
          provider_opts: [working_folder: scratch_1, project_root: dir_1]
        )

      reconciled_1 =
        in_flight_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1)
        |> await_editor_move_event()

      assert [{ref_1, _entry}] =
               Map.to_list(reconciled_1.agent_connection.scratch_transfer_watches)

      # Move 2 runs on new_1 (chat-only to target_2) and commits canon_2.
      moved_2 =
        reconciled_1
        |> dispatch_editor_event(
          {:agent_event, new_1, {:move_to_project_requested, id_1, target_2, true}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               moved_2.shell_runtime.state.modal

      moved_2 =
        MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(moved_2), ctx_2)
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(moved_2, id_1)

      # new_1 stops while Move 1's watch is still pending, posting Move 1's stop warning card.
      stopped_1 =
        dispatch_editor_event(
          moved_2,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_1, pid: new_1, reason: :normal}}
        )

      assert [%{title: stop_card}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 stopped_1.feedback.notifications
               ).items

      assert stop_card =~ Project.collapse_home(target_1)

      # Move 1's old worker finally succeeds: stop card retires and outcome is reported,
      # but recorded project stays at canon_2 rather than rolling back to canon_1.
      send(old_1, :unblock_cwf)
      after_late_1 = await_editor_move_event(stopped_1)

      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(after_late_1, id_1)
      assert after_late_1.agent_connection.scratch_transfer_watches == %{}
      refute Map.has_key?(after_late_1.agent_connection.project_move_attempt_seqs, ref_1)

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               after_late_1.feedback.notifications
             ).items == []

      assert after_late_1.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_1)}; chat remains in #{Project.collapse_home(canon_2)}."

      refute after_late_1.shell_runtime.state.notice.message =~ "Moved chat"
    end

    test "orders two outstanding watched moves across restarts at terminal stop in both arrival orders and reports stale chat-only outcomes accurately",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-two-watches-order-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # Helper setup: two outstanding moves A (on old_pid) and B (on mid_pid) when stop_pid stops.
      run_two_watches_case = fn tag, move_a_files?, move_b_files?, finish_order ->
        id = "session-two-watches-#{tag}-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(id)
        File.mkdir_p!(scratch_dir)
        File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule ProtoTwoWatches do end")
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        old_pid = spawn(fn -> blocking_session_loop(parent, scratch, :block_cwf_success) end)
        on_exit(fn -> send(old_pid, :stop) end)

        target_a = Path.join(outside_base, "#{tag}-a")
        target_b = Path.join(outside_base, "#{tag}-b")
        File.mkdir_p!(Path.join(target_a, ".git"))
        File.mkdir_p!(Path.join(target_b, ".git"))
        {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

        prompted_a =
          %{
            base_state
            | feedback: %{
                base_state.feedback
                | notifications: MingaEditor.UI.NotificationCenter.new()
              }
          }
          |> attach_session(id, old_pid)
          |> ConversationWorkflow.open(id)
          |> dispatch_editor_event(
            {:agent_event, old_pid, {:move_to_project_requested, id, target_a, false}}
          )
          |> await_editor_move_event()

        assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
                 prompted_a.shell_runtime.state.modal

        ans_a = if move_a_files?, do: "y", else: "n"

        in_flight_a =
          MoveToProjectConfirm.on_submit(ans_a, ModalWorkflow.close(prompted_a), ctx_a)

        assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}

        # old_pid restarts to mid_pid (still in Scratch); watch_a remains pending.
        mid_pid = spawn(fn -> blocking_session_loop(parent, scratch, :block_cwf_success) end)
        on_exit(fn -> send(mid_pid, :stop) end)

        reconciled_a =
          in_flight_a
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_pid, mid_pid))
          |> ProjectMove.session_restarted(id, old_pid, mid_pid)
          |> await_editor_move_event()

        assert [{ref_a, _}] =
                 Map.to_list(reconciled_a.agent_connection.scratch_transfer_watches)

        # Move B starts on mid_pid and also blocks inside change_working_folder.
        prompted_b =
          reconciled_a
          |> dispatch_editor_event(
            {:agent_event, mid_pid, {:move_to_project_requested, id, target_b, false}}
          )
          |> await_editor_move_event()

        assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
                 prompted_b.shell_runtime.state.modal

        ans_b = if move_b_files?, do: "y", else: "n"

        in_flight_b =
          MoveToProjectConfirm.on_submit(ans_b, ModalWorkflow.close(prompted_b), ctx_b)

        assert_receive {:change_working_folder_blocked, _worker_b, {:project, ^canon_b}}

        # mid_pid restarts to end_pid (still in Scratch), then end_pid stops while BOTH watches are pending.
        end_pid =
          start_session(
            session_id: id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        reconciled_b =
          in_flight_b
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, mid_pid, end_pid))
          |> ProjectMove.session_restarted(id, mid_pid, end_pid)
          |> await_editor_move_event()

        assert map_size(reconciled_b.agent_connection.scratch_transfer_watches) == 2

        stopped =
          dispatch_editor_event(
            reconciled_b,
            {:minga_event, :agent_session_stopped,
             %SessionManager.SessionStoppedEvent{session_id: id, pid: end_pid, reason: :normal}}
          )

        stop_cards =
          MingaEditor.RenderModel.UI.NotificationsBuilder.build(stopped.feedback.notifications).items

        assert [_, _] = stop_cards

        {first_done, second_done} =
          case finish_order do
            :a_then_b ->
              send(old_pid, :unblock_cwf)
              after_a = await_editor_move_event(stopped)
              assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(after_a, id)

              send(mid_pid, :unblock_cwf)
              after_b = await_editor_move_event(after_a)
              {after_a, after_b}

            :b_then_a ->
              send(mid_pid, :unblock_cwf)
              after_b = await_editor_move_event(stopped)
              assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(after_b, id)

              send(old_pid, :unblock_cwf)
              after_a = await_editor_move_event(after_b)
              {after_b, after_a}
          end

        assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(second_done, id)
        assert second_done.agent_connection.scratch_transfer_watches == %{}
        refute Map.has_key?(second_done.agent_connection.project_move_attempt_seqs, ref_a)

        assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 second_done.feedback.notifications
               ).items == []

        {canon_a, canon_b, first_done, second_done}
      end

      # Order 1: A arrives first (commits A), then B arrives second (MUST still commit B!).
      {canon_1a, canon_1b, first_1, second_1} =
        run_two_watches_case.("order1", true, false, :a_then_b)

      assert first_1.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"
      assert first_1.shell_runtime.state.notice.message =~ Project.collapse_home(canon_1a)

      assert second_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_1b)}."

      # Order 2a: B arrives first (commits B), then A (move_files?: true) arrives stale.
      {canon_2a, canon_2b, first_2a, second_2a} =
        run_two_watches_case.("order2-scratch", true, false, :b_then_a)

      assert first_2a.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_2b)}."

      assert second_2a.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_2a)}; chat remains in #{Project.collapse_home(canon_2b)}."

      refute second_2a.shell_runtime.state.notice.message =~ "Moved chat"

      # Order 2b: B arrives first (commits B), then A (move_files?: false, chat-only) arrives stale.
      {canon_3a, canon_3b, first_2b, second_2b} =
        run_two_watches_case.("order2-chatonly", false, true, :b_then_a)

      assert first_2b.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"
      assert first_2b.shell_runtime.state.notice.message =~ Project.collapse_home(canon_3b)

      assert second_2b.shell_runtime.state.notice.message ==
               "Earlier move to #{Project.collapse_home(canon_3a)} finished after a newer move; chat remains in #{Project.collapse_home(canon_3b)}."

      refute second_2b.shell_runtime.state.notice.message =~ "Moved chat"
      refute String.downcase(second_2b.shell_runtime.state.notice.message) =~ "scratch"
    end

    test "retires chat-only watch once replacement confirms destination so subsequent stop creates no warning card",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-retire-chat-only-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-retire-chat-only-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoRetireChatOnly do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, :block_cwf_success) end)
      on_exit(fn -> send(old_s, :stop) end)

      target_a = Path.join(outside_base, "retire-chat-only-dest")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      prompted =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted), ctx)
      {ref_a, _epoch} = Map.fetch!(in_flight.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}

      new_s =
        start_session(
          session_id: id,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      reconciled =
        in_flight
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s)
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(reconciled, id)

      assert reconciled.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_a)}."

      assert reconciled.agent_connection.scratch_transfer_watches == %{}
      refute Map.has_key?(reconciled.agent_connection.project_move_attempt_seqs, ref_a)

      # Stopping the replacement right afterward must not emit any "Could not confirm move" card.
      stopped =
        dispatch_editor_event(
          reconciled,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id, pid: new_s, reason: :normal}}
        )

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(stopped.feedback.notifications).items ==
               []

      send(old_s, :unblock_cwf)
      late_done = await_editor_move_event(stopped)
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(late_done, id)

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               late_done.feedback.notifications
             ).items == []
    end

    test "consumes restart reconcile sequence captured at start and preserves read authority when path matches cached root",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-reconcile-seq-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-reconcile-seq-#{System.unique_integer([:positive])}"
      repo_a = Path.join(outside_base, "seq-repo-a")
      repo_b = Path.join(outside_base, "seq-repo-b")
      repo_c = Path.join(outside_base, "seq-repo-c")
      File.mkdir_p!(Path.join(repo_a, ".git"))
      File.mkdir_p!(Path.join(repo_b, ".git"))
      File.mkdir_p!(Path.join(repo_c, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(repo_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(repo_b)
      {:ok, canon_c} = Minga.Project.Root.canonical_path(repo_c)

      # 1. Cached root == canon_a; Move 1 (to repo_b) restarts to new_a still in canon_a.
      old_a =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, :block_cwf_success) end)

      on_exit(fn -> send(old_a, :stop) end)

      in_flight_1 =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id, old_a)
        |> Conversations.update(id, &Conversation.in_project(&1, canon_a))
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_a, {:move_to_project_requested, id, repo_b, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_b}}

      new_a =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, :block_cwf_success) end)

      on_exit(fn -> send(new_a, :stop) end)

      restarting_1 =
        in_flight_1
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_a, new_a))
        |> ProjectMove.session_restarted(id, old_a, new_a)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^new_a, {:project, ^canon_a}, _, _, _,
                       _}} = reconcile_1_msg

      # Move 2 (to repo_c) starts on new_a BEFORE reconcile_1 arrives!
      in_flight_2 =
        restarting_1
        |> dispatch_editor_event(
          {:agent_event, new_a, {:move_to_project_requested, id, repo_c, false}}
        )
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_c}}

      # Deliver reconcile_1 (path == cached canon_a): uses captured seq (< seq_2) and records authority (> seq_1).
      after_reconcile_1 = dispatch_editor_event(in_flight_2, reconcile_1_msg)

      # new_a stops while watch_1 (seq_1) and Move 2 (seq_2) are both pending.
      stopped =
        dispatch_editor_event(
          after_reconcile_1,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id, pid: new_a, reason: :normal}}
        )

      # Old watch_1 (seq_1 < reconcile_1_seq) finishes first: rejected as stale against canon_a!
      send(old_a, :unblock_cwf)
      after_old_1 = await_editor_move_event(stopped)
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(after_old_1, id)

      assert after_old_1.shell_runtime.state.notice.message ==
               "Earlier move to #{Project.collapse_home(canon_b)} finished after a newer move; chat remains in #{Project.collapse_home(canon_a)}."

      # Newer watch_2 (seq_2 > reconcile_1_seq) finishes second: NOT outranked by reconcile_1, moves chat to canon_c!
      send(new_a, :unblock_cwf)
      after_new_2 = await_editor_move_event(after_old_1)
      assert {:ok, %{project_root: ^canon_c}} = Conversations.fetch(after_new_2, id)

      assert after_new_2.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_c)}."
    end

    test "applies folder authority to buffered watch successes and stale partial failures in both delivery orders",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-buffered-stale-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()

      # 1. Worker :ok arrives BEFORE replacement read, while replacement read establishes canon_2.
      id_1 = "session-buffered-stale-ok-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoBufferedStale do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, :block_cwf_success) end)
      on_exit(fn -> send(old_1, :stop) end)

      target_1 = Path.join(outside_base, "buffered-first")
      target_2 = Path.join(outside_base, "buffered-second")
      File.mkdir_p!(Path.join(target_1, ".git"))
      File.mkdir_p!(Path.join(target_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(target_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(target_2)

      prompted_1 =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_1}}

      new_1 =
        start_session(
          session_id: id_1,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      restarting_1 =
        in_flight_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_1, ^new_1, {:project, ^canon_2}, _, _,
                       _, _}} = reconcile_1_msg

      # Worker finishes first (buffered into scratch_transfer_watches while restart_pending is held).
      send(old_1, :unblock_cwf)
      buffered_1 = await_editor_move_event(restarting_1)

      # Now replacement read arrives with canon_2 != canon_1: must keep canon_2 and report scratch transfer honestly!
      done_1 = dispatch_editor_event(buffered_1, reconcile_1_msg)
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done_1, id_1)

      assert done_1.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_1)}; chat remains in #{Project.collapse_home(canon_2)}."

      refute done_1.shell_runtime.state.notice.message =~ "Moved chat"

      # 2. Partial failure (:committed_with_error) arriving AFTER a newer folder won in both delivery orders.
      # 2a. Replacement read before partial failure (stopped chat).
      id_2 = "session-stale-partial-err-a-#{System.unique_integer([:positive])}"
      {:scratch, dir_2} = scratch_2 = WorkingFolder.scratch(id_2)
      File.mkdir_p!(dir_2)
      File.write!(Path.join(dir_2, "proto.ex"), "defmodule ProtoPartialA do end")
      on_exit(fn -> File.rm_rf(dir_2) end)

      old_2 =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_2, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_2, :stop) end)

      target_2a = Path.join(outside_base, "partial-a-first")
      File.mkdir_p!(Path.join(target_2a, ".git"))
      {:ok, canon_2a} = Minga.Project.Root.canonical_path(target_2a)

      prompted_2 =
        %{
          done_1
          | feedback: %{done_1.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> dispatch_editor_event(
          {:agent_event, old_2, {:move_to_project_requested, id_2, target_2a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_2a}}

      new_2 =
        start_session(
          session_id: id_2,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      reconciled_2 =
        in_flight_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2)
        |> await_editor_move_event()

      stopped_2 =
        dispatch_editor_event(
          reconciled_2,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id_2, pid: new_2, reason: :normal}}
        )

      send(old_2, :unblock_cwf)
      after_partial_a = await_editor_move_event(stopped_2)
      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(after_partial_a, id_2)

      assert after_partial_a.shell_runtime.state.notice.message =~
               "Earlier move to #{Project.collapse_home(canon_2a)} could not move scratch files"

      assert after_partial_a.shell_runtime.state.notice.message =~
               "chat remains in #{Project.collapse_home(canon_2)}"

      refute after_partial_a.shell_runtime.state.notice.message =~ "Moved chat"

      assert [err_card_a] = after_partial_a.feedback.notifications.items

      assert err_card_a.title =~
               "Earlier move to #{Project.collapse_home(canon_2a)} could not move scratch files"

      assert err_card_a.title =~ "chat remains in #{Project.collapse_home(canon_2)}"
      assert err_card_a.body =~ "already exists"
      refute err_card_a.title =~ "Moved chat"

      # 2b. Partial failure arrives BEFORE replacement read establishing different folder canon_2.
      id_3 = "session-stale-partial-err-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_3} = scratch_3 = WorkingFolder.scratch(id_3)
      File.mkdir_p!(dir_3)
      File.write!(Path.join(dir_3, "proto.ex"), "defmodule ProtoPartialB do end")
      on_exit(fn -> File.rm_rf(dir_3) end)

      old_3 =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_3, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_3, :stop) end)

      target_2b = Path.join(outside_base, "partial-b-first")
      File.mkdir_p!(Path.join(target_2b, ".git"))
      {:ok, canon_2b} = Minga.Project.Root.canonical_path(target_2b)

      prompted_3 =
        %{
          after_partial_a
          | feedback: %{
              after_partial_a.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> dispatch_editor_event(
          {:agent_event, old_3, {:move_to_project_requested, id_3, target_2b, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      assert_receive {:change_working_folder_blocked, _worker_3, {:project, ^canon_2b}}

      new_3 =
        start_session(
          session_id: id_3,
          provider_opts: [working_folder: {:project, canon_2}, project_root: canon_2]
        )

      restarting_3 =
        in_flight_3
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, new_3))
        |> ProjectMove.session_restarted(id_3, old_3, new_3)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_3, ^new_3, {:project, ^canon_2}, _, _,
                       _, _}} = reconcile_3_msg

      # 2b. Partial failure arrives BEFORE replacement read (without working_folder_changed) establishing canon_2.
      send(old_3, :unblock_cwf)
      buffered_err_3 = await_editor_move_event(restarting_3)

      assert [provisional_card] = buffered_err_3.feedback.notifications.items
      assert provisional_card.title =~ "waiting to confirm chat folder"
      refute provisional_card.title =~ "Moved chat"

      done_3 = dispatch_editor_event(buffered_err_3, reconcile_3_msg)

      assert {:ok, %{project_root: ^canon_2}} = Conversations.fetch(done_3, id_3)

      assert [err_card_b] = done_3.feedback.notifications.items
      assert err_card_b.repeat_count == 1

      assert err_card_b.title =~
               "Earlier move to #{Project.collapse_home(canon_2b)} could not move scratch files"

      assert err_card_b.title =~ "chat remains in #{Project.collapse_home(canon_2)}"
      assert err_card_b.body =~ "already exists"
      refute err_card_b.title =~ "Moved chat"
      refute err_card_b.title =~ "waiting to confirm chat folder"
    end

    test "stale early-exit scratch notice with folder_fresh? == false names earlier attempt and current chat folder",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-stale-early-exit-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-stale-early-exit-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoStaleEarlyExit do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, :commit_before_block) end)
      on_exit(fn -> send(old_s, :stop) end)

      target_a = Path.join(outside_base, "stale-early-first")
      target_b = Path.join(outside_base, "stale-early-second")
      File.mkdir_p!(Path.join(target_a, ".git"))
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      prompted =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx_1)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_a}}
      Process.exit(old_s, :kill)
      after_exit = await_editor_move_event(in_flight)

      assert {_ref_1, ^target_a, :unmoved} =
               after_exit.agent_connection.early_exit_scratch_checks[id]

      new_s =
        start_session(
          session_id: id,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      restarted =
        after_exit
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^new_s, {:project, ^canon_a}, _, _, _,
                       _}} = reconcile_msg

      # Move 2 (to target_b != target_a) completes before reconcile_msg is processed.
      moved_b =
        restarted
        |> dispatch_editor_event(
          {:agent_event, new_s, {:move_to_project_requested, id, target_b, true}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(moved_b, id)

      # Deliver older reconcile_msg with folder_fresh? == false: keeps Scratch warning without claiming Moved chat to A.
      done = dispatch_editor_event(moved_b, reconcile_msg)

      assert done.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(done, id)
      assert File.exists?(Path.join(dir_s, "proto.ex"))

      expected_msg =
        "Earlier move attempt to #{Project.collapse_home(canon_a)} completed before restart, but scratch files were not moved and remain in Scratch; chat remains in #{Project.collapse_home(canon_b)}."

      assert done.shell_runtime.state.notice.message == expected_msg
      refute done.shell_runtime.state.notice.message =~ "Moved chat"

      assert [card] = done.feedback.notifications.items
      assert card.repeat_count == 1
      assert card.title == expected_msg
      refute card.title =~ "Moved chat"
    end

    test "retires confirmed chat-only watch even after a newer rejected request displaced restart_pending_project_moves",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-displaced-chat-only-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      id = "session-displaced-chat-only-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id)
      File.mkdir_p!(dir_s)
      File.write!(Path.join(dir_s, "proto.ex"), "defmodule ProtoDisplacedChatOnly do end")
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = spawn(fn -> blocking_session_loop(parent, scratch_s, :block_cwf_success) end)
      on_exit(fn -> send(old_s, :stop) end)

      target_a = Path.join(outside_base, "displaced-chat-only-a")
      File.mkdir_p!(Path.join(target_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(target_a)

      prompted =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> dispatch_editor_event(
          {:agent_event, old_s, {:move_to_project_requested, id, target_a, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted), ctx)
      {ref_a, _epoch} = Map.fetch!(in_flight.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _worker_a, {:project, ^canon_a}}

      new_s =
        start_session(
          session_id: id,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      restarting =
        in_flight
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id, ^new_s, {:project, ^canon_a}, _, _, _,
                       _}} = reconcile_msg

      # Newer request displaces restart_pending_project_moves and then fails validation.
      after_rejected =
        restarting
        |> dispatch_editor_event(
          {:agent_event, new_s, {:move_to_project_requested, id, "relative/bad-path", false}}
        )
        |> await_editor_move_event()

      assert after_rejected.agent_connection.restart_pending_project_moves == %{}
      assert Map.has_key?(after_rejected.agent_connection.scratch_transfer_watches, ref_a)

      # Held reconcile arrives confirming canon_a: chat-only watch is retired even without restart_pending.
      confirmed = dispatch_editor_event(after_rejected, reconcile_msg)
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(confirmed, id)
      assert confirmed.agent_connection.scratch_transfer_watches == %{}
      refute Map.has_key?(confirmed.agent_connection.project_move_attempt_seqs, ref_a)

      stopped =
        dispatch_editor_event(
          confirmed,
          {:minga_event, :agent_session_stopped,
           %SessionManager.SessionStoppedEvent{session_id: id, pid: new_s, reason: :normal}}
        )

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(stopped.feedback.notifications).items ==
               []

      send(old_s, :unblock_cwf)
      after_late = await_editor_move_event(stopped)
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(after_late, id)

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               after_late.feedback.notifications
             ).items == []
    end

    test "reports only known scratch or partial-failure outcome while pending folder resync is unconfirmed and updates accurately when replacement holds B",
         %{tmp_dir: dir} do
      %{state: base_state} = setup_two_scratch_conversations(dir)

      outside_base =
        Path.join(
          System.tmp_dir!(),
          "minga-project-move-awaiting-resync-b-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(outside_base)
      {:ok, outside_base} = Minga.Project.Root.canonical_path(outside_base)
      on_exit(fn -> File.rm_rf(outside_base) end)

      parent = self()
      target_b = Path.join(outside_base, "awaiting-actual-b")
      File.mkdir_p!(Path.join(target_b, ".git"))
      {:ok, canon_b} = Minga.Project.Root.canonical_path(target_b)

      # 1. Worker :ok to A arrives BEFORE inconclusive read, while replacement actually holds B.
      id_1 = "session-awaiting-ok-order-a-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.mkdir_p!(dir_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoAwaiting1 do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, scratch_1, :block_cwf_success) end)
      on_exit(fn -> send(old_1, :stop) end)

      target_a1 = Path.join(outside_base, "awaiting-a1")
      File.mkdir_p!(Path.join(target_a1, ".git"))
      {:ok, canon_a1} = Minga.Project.Root.canonical_path(target_a1)

      prompted_1 =
        %{
          base_state
          | feedback: %{
              base_state.feedback
              | notifications: MingaEditor.UI.NotificationCenter.new()
            }
        }
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> dispatch_editor_event(
          {:agent_event, old_1, {:move_to_project_requested, id_1, target_a1, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _worker_1, {:project, ^canon_a1}}

      new_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(new_1, :stop) end)

      restarting_1 =
        in_flight_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1, max_reconcile_retries: 0)

      assert_receive {:project_move_event,
                      {:session_restarted_reconciled, ^id_1, ^new_1, nil, _, _, _, _}} =
                       exhaust_1_msg

      send(old_1, :unblock_cwf)
      after_worker_1 = await_editor_move_event(restarting_1)
      after_exhaust_1 = dispatch_editor_event(after_worker_1, exhaust_1_msg)

      assert {:awaiting_folder, ^ref_1, ^canon_a1, {:ok, false, true}} =
               after_exhaust_1.agent_connection.pending_folder_resyncs[id_1]

      assert after_exhaust_1.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a1)}; chat folder is still unconfirmed."

      refute after_exhaust_1.shell_runtime.state.notice.message =~ "Moved chat"

      send(new_1, :recover_folder)

      done_1 =
        after_exhaust_1
        |> ProjectMove.resync_pending_folder(id_1)
        |> await_editor_move_event()

      assert done_1.agent_connection.pending_folder_resyncs == %{}
      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(done_1, id_1)

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_1.feedback.notifications).items ==
               []

      assert done_1.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a1)}; chat remains in #{Project.collapse_home(canon_b)}."

      refute done_1.shell_runtime.state.notice.message =~ "Moved chat"

      # 2. Inconclusive read BEFORE worker :ok to A, while replacement actually holds B.
      id_2 = "session-awaiting-ok-order-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_2} = scratch_2 = WorkingFolder.scratch(id_2)
      File.mkdir_p!(dir_2)
      File.write!(Path.join(dir_2, "proto.ex"), "defmodule ProtoAwaiting2 do end")
      on_exit(fn -> File.rm_rf(dir_2) end)

      old_2 = spawn(fn -> blocking_session_loop(parent, scratch_2, :block_cwf_success) end)
      on_exit(fn -> send(old_2, :stop) end)

      target_a2 = Path.join(outside_base, "awaiting-a2")
      File.mkdir_p!(Path.join(target_a2, ".git"))
      {:ok, canon_a2} = Minga.Project.Root.canonical_path(target_a2)

      prompted_2 =
        %{
          done_1
          | feedback: %{done_1.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> dispatch_editor_event(
          {:agent_event, old_2, {:move_to_project_requested, id_2, target_a2, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _worker_2, {:project, ^canon_a2}}

      new_2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(new_2, :stop) end)

      exhausted_2 =
        in_flight_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      send(old_2, :unblock_cwf)
      after_worker_2 = await_editor_move_event(exhausted_2)

      assert {:awaiting_folder, ^ref_2, ^canon_a2, {:ok, false, true}} =
               after_worker_2.agent_connection.pending_folder_resyncs[id_2]

      assert after_worker_2.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a2)}; chat folder is still unconfirmed."

      refute after_worker_2.shell_runtime.state.notice.message =~ "Moved chat"

      send(new_2, :recover_folder)

      done_2 =
        after_worker_2
        |> ProjectMove.resync_pending_folder(id_2)
        |> await_editor_move_event()

      assert done_2.agent_connection.pending_folder_resyncs == %{}
      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(done_2, id_2)

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_2.feedback.notifications).items ==
               []

      assert done_2.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a2)}; chat remains in #{Project.collapse_home(canon_b)}."

      refute done_2.shell_runtime.state.notice.message =~ "Moved chat"

      # 3. Partial failure (:committed_with_error) with inconclusive read while replacement holds B.
      id_3 = "session-awaiting-partial-err-#{System.unique_integer([:positive])}"
      {:scratch, dir_3} = scratch_3 = WorkingFolder.scratch(id_3)
      File.mkdir_p!(dir_3)
      File.write!(Path.join(dir_3, "proto.ex"), "defmodule ProtoAwaiting3 do end")
      on_exit(fn -> File.rm_rf(dir_3) end)

      old_3 =
        spawn_link(fn ->
          blocking_session_loop(parent, scratch_3, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_3, :stop) end)

      target_a3 = Path.join(outside_base, "awaiting-a3")
      File.mkdir_p!(Path.join(target_a3, ".git"))
      {:ok, canon_a3} = Minga.Project.Root.canonical_path(target_a3)

      prompted_3 =
        %{
          done_2
          | feedback: %{done_2.feedback | notifications: MingaEditor.UI.NotificationCenter.new()}
        }
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> dispatch_editor_event(
          {:agent_event, old_3, {:move_to_project_requested, id_3, target_a3, false}}
        )
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      {ref_3, _epoch_3} = Map.fetch!(in_flight_3.agent_connection.project_move_requests, id_3)
      assert_receive {:change_working_folder_blocked, _worker_3, {:project, ^canon_a3}}

      new_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(new_3, :stop) end)

      exhausted_3 =
        in_flight_3
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, new_3))
        |> ProjectMove.session_restarted(id_3, old_3, new_3, max_reconcile_retries: 0)
        |> await_editor_move_event()

      send(old_3, :unblock_cwf)
      after_err_3 = await_editor_move_event(exhausted_3)

      assert {:awaiting_folder, ^ref_3, ^canon_a3, {:committed_with_error, {:collision, _}}} =
               after_err_3.agent_connection.pending_folder_resyncs[id_3]

      assert [%{title: wait_err_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 after_err_3.feedback.notifications
               ).items

      assert wait_err_title =~ "waiting to confirm chat folder"
      refute wait_err_title =~ "Moved chat"

      send(new_3, :recover_folder)

      done_3 =
        after_err_3
        |> ProjectMove.resync_pending_folder(id_3)
        |> await_editor_move_event()

      assert done_3.agent_connection.pending_folder_resyncs == %{}
      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(done_3, id_3)

      assert [final_err_card] = done_3.feedback.notifications.items
      assert final_err_card.repeat_count == 1

      assert final_err_card.title =~
               "Earlier move to #{Project.collapse_home(canon_a3)} could not move scratch files"

      assert final_err_card.title =~ "chat remains in #{Project.collapse_home(canon_b)}"
      assert final_err_card.body =~ "already exists"
      refute final_err_card.title =~ "Moved chat"
      refute final_err_card.title =~ "waiting to confirm chat folder"
    end

    test "Move 2 entering restart recovery preserves Move 1 awaiting_folder permanent card and prunes ref_1 across folder-reply and exhaustion paths",
         %{tmp_dir: dir} do
      parent = self()

      # 1. Folder-reply path (folder_fresh? == true): Move 1 awaiting_folder {:committed_with_error, _}
      #    displaced by Move 2 {:retired_executing, ...} confirming canon_b.
      id_1 = "session-await-displace-reply-#{System.unique_integer([:positive])}"
      {:scratch, scratch_1} = WorkingFolder.scratch(id_1)
      proj_a1 = Path.join(dir, "proj-a1-#{System.unique_integer([:positive])}")
      proj_b1 = Path.join(dir, "proj-b1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a1, ".git"))
      File.mkdir_p!(Path.join(proj_b1, ".git"))
      {:ok, canon_a1} = Minga.Project.Root.canonical_path(proj_a1)
      {:ok, canon_b1} = Minga.Project.Root.canonical_path(proj_b1)
      File.mkdir_p!(scratch_1)
      File.write!(Path.join(scratch_1, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_1) end)

      old_1 =
        spawn(fn ->
          blocking_session_loop(parent, {:scratch, scratch_1}, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_1, :stop) end)

      state_1 =
        make_state(dir)
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)

      prompted_1 =
        state_1
        |> ProjectMove.handle_tool_request(id_1, canon_a1, old_1)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_a1}}

      mid_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b1}, :nil_always) end)
      on_exit(fn -> send(mid_1, :stop) end)

      exhausted_1 =
        in_flight_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, mid_1))
        |> ProjectMove.session_restarted(id_1, old_1, mid_1, max_reconcile_retries: 0)
        |> await_editor_move_event()

      send(old_1, :unblock_cwf)
      after_err_1 = await_editor_move_event(exhausted_1)

      assert {:awaiting_folder, ^ref_1, ^canon_a1, {:committed_with_error, {:collision, _}}} =
               after_err_1.agent_connection.pending_folder_resyncs[id_1]

      assert Map.has_key?(after_err_1.agent_connection.project_move_attempt_seqs, ref_1)

      # Move 2 starts on mid_1, blocks in cwf, and restarts to new_1 confirming canon_b1.
      send(mid_1, :rearm_block)

      in_flight_2 =
        after_err_1
        |> ProjectMove.handle_tool_request(id_1, canon_b1, mid_1)
        |> await_editor_move_event()

      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_b1}}
      new_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b1}, false) end)
      on_exit(fn -> send(new_1, :stop) end)

      reconciled_1 =
        in_flight_2
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, mid_1, new_1))
        |> ProjectMove.session_restarted(id_1, mid_1, new_1, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert reconciled_1.agent_connection.pending_folder_resyncs == %{}
      refute Map.has_key?(reconciled_1.agent_connection.project_move_attempt_seqs, ref_1)
      refute Map.has_key?(reconciled_1.agent_connection.project_move_attempt_seqs, ref_2)
      assert {:ok, %{project_root: ^canon_b1}} = Conversations.fetch(reconciled_1, id_1)

      assert reconciled_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_b1)}."

      provisional_id_1 = "project_move:unresolved:#{id_1}:#{:erlang.ref_to_list(ref_1)}"
      refute Enum.any?(reconciled_1.feedback.notifications.items, &(&1.id == provisional_id_1))

      assert [card_1] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 reconciled_1.feedback.notifications
               ).items

      assert card_1.title =~
               "Earlier move to #{Project.collapse_home(canon_a1)} could not move scratch files"

      assert card_1.title =~ "chat remains in #{Project.collapse_home(canon_b1)}"
      refute card_1.title =~ "waiting to confirm chat folder"

      # 2. Stale folder reply with {:interrupted_prepare, ...} never claims "chat remains in ...".
      stale_reconcile =
        in_flight_2
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, mid_1, new_1))
        |> ProjectMove.session_restarted(id_1, mid_1, new_1, max_reconcile_retries: 0)

      captured_reconcile =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_1, ^new_1, {:project, ^canon_b1}, :idle,
            captured_s, captured_f, _seq} = msg} ->
            {captured_s, captured_f, msg}
        after
          1_000 -> flunk("expected reconcile reply")
        end

      {_cs, _cf, reconcile_msg} = captured_reconcile

      interrupted_state =
        stale_reconcile
        |> EditorState.pop_restart_pending_project_move(id_1)
        |> elem(1)
        |> then(fn s ->
          put_in(
            s.agent_connection.restart_pending_project_moves[id_1],
            {:interrupted_prepare, ref_2, canon_b1}
          )
        end)
        |> EditorState.note_conversation_folder_event(id_1)
        |> ProjectMove.receive_event(reconcile_msg)

      refute Map.has_key?(interrupted_state.agent_connection.project_move_attempt_seqs, ref_1)

      assert [stale_card] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 interrupted_state.feedback.notifications
               ).items

      assert stale_card.title =~
               "Could not move scratch files for #{Project.collapse_home(canon_a1)}"

      assert stale_card.title =~ "chat folder could not be confirmed"
      refute stale_card.title =~ "chat remains in"

      assert interrupted_state.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_b1)} was interrupted when the chat session restarted."

      # 3. Exhaustion path with Move 2 {:retired_executing, ...} and Move 1 {:committed_with_error, _}.
      id_2 = "session-await-displace-exhaust-#{System.unique_integer([:positive])}"
      {:scratch, scratch_2} = WorkingFolder.scratch(id_2)
      proj_a2 = Path.join(dir, "proj-a2-#{System.unique_integer([:positive])}")
      proj_b2 = Path.join(dir, "proj-b2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a2, ".git"))
      File.mkdir_p!(Path.join(proj_b2, ".git"))
      {:ok, canon_a2} = Minga.Project.Root.canonical_path(proj_a2)
      {:ok, canon_b2} = Minga.Project.Root.canonical_path(proj_b2)
      File.mkdir_p!(scratch_2)
      File.write!(Path.join(scratch_2, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_2) end)

      old_2 =
        spawn(fn ->
          blocking_session_loop(parent, {:scratch, scratch_2}, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_2, :stop) end)

      state_2 =
        make_state(dir)
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)

      prompted_3 =
        state_2
        |> ProjectMove.handle_tool_request(id_2, canon_a2, old_2)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      {ref_3, _epoch_3} = Map.fetch!(in_flight_3.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w3, {:project, ^canon_a2}}

      mid_2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b2}, true) end)
      on_exit(fn -> send(mid_2, :stop) end)
      # Force mid_2 reconcile read to return nil once so exhaustion records awaiting_folder first.
      mid_2_nil =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_b2}, :nil_always) end)

      on_exit(fn -> send(mid_2_nil, :stop) end)

      exhausted_2 =
        in_flight_3
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, mid_2_nil))
        |> ProjectMove.session_restarted(id_2, old_2, mid_2_nil, max_reconcile_retries: 0)
        |> await_editor_move_event()

      send(old_2, :unblock_cwf)
      after_err_2 = await_editor_move_event(exhausted_2)

      assert {:awaiting_folder, ^ref_3, ^canon_a2, {:committed_with_error, {:collision, _}}} =
               after_err_2.agent_connection.pending_folder_resyncs[id_2]

      # Move 2 blocks in cwf on mid_2 and restarts to new_2 which exhausts reads too.
      in_flight_4 =
        after_err_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, mid_2_nil, mid_2))
        |> ProjectMove.handle_tool_request(id_2, canon_b2, mid_2)
        |> await_editor_move_event()

      {ref_4, _epoch_4} = Map.fetch!(in_flight_4.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w4, {:project, ^canon_b2}}

      new_2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b2}, :nil_always) end)
      on_exit(fn -> send(new_2, :stop) end)

      exhausted_both =
        in_flight_4
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, mid_2, new_2))
        |> ProjectMove.session_restarted(id_2, mid_2, new_2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      refute Map.has_key?(exhausted_both.agent_connection.project_move_attempt_seqs, ref_3)

      assert {:retired_executing, ^ref_4, ^canon_b2, false} =
               exhausted_both.agent_connection.pending_folder_resyncs[id_2]

      provisional_id_3 = "project_move:unresolved:#{id_2}:#{:erlang.ref_to_list(ref_3)}"
      refute Enum.any?(exhausted_both.feedback.notifications.items, &(&1.id == provisional_id_3))

      titles =
        Enum.map(
          MingaEditor.RenderModel.UI.NotificationsBuilder.build(
            exhausted_both.feedback.notifications
          ).items,
          & &1.title
        )

      assert Enum.any?(
               titles,
               &(&1 =~ "Could not move scratch files for #{Project.collapse_home(canon_a2)}" and
                   &1 =~ "chat folder could not be confirmed")
             )

      assert Enum.any?(
               titles,
               &(&1 =~
                   "Could not confirm whether chat moved to #{Project.collapse_home(canon_b2)}")
             )

      # 4. Exhaustion path with {:interrupted_prepare, ...} displacing {:awaiting_folder, ..., {:ok, _, true}}.
      id_3 = "session-await-ok-exhaust-#{System.unique_integer([:positive])}"
      {:scratch, scratch_3} = WorkingFolder.scratch(id_3)
      proj_a3 = Path.join(dir, "proj-a3-#{System.unique_integer([:positive])}")
      proj_b3 = Path.join(dir, "proj-b3-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a3, ".git"))
      File.mkdir_p!(Path.join(proj_b3, ".git"))
      {:ok, canon_a3} = Minga.Project.Root.canonical_path(proj_a3)
      {:ok, canon_b3} = Minga.Project.Root.canonical_path(proj_b3)
      File.mkdir_p!(scratch_3)
      File.write!(Path.join(scratch_3, "note.txt"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_3) end)

      old_3 =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_3}, :block_cwf_success) end)

      on_exit(fn -> send(old_3, :stop) end)

      state_3 =
        make_state(dir)
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)

      prompted_5 =
        state_3
        |> ProjectMove.handle_tool_request(id_3, canon_a3, old_3)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_5}}} =
               prompted_5.shell_runtime.state.modal

      in_flight_5 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_5), ctx_5)
      {ref_5, _epoch_5} = Map.fetch!(in_flight_5.agent_connection.project_move_requests, id_3)
      assert_receive {:change_working_folder_blocked, _w5, {:project, ^canon_a3}}

      mid_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_a3}, :nil_always) end)
      on_exit(fn -> send(mid_3, :stop) end)

      exhausted_3 =
        in_flight_5
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, mid_3))
        |> ProjectMove.session_restarted(id_3, old_3, mid_3, max_reconcile_retries: 0)
        |> await_editor_move_event()

      send(old_3, :unblock_cwf)
      after_ok_3 = await_editor_move_event(exhausted_3)

      assert {:awaiting_folder, ^ref_5, ^canon_a3, {:ok, false, true}} =
               after_ok_3.agent_connection.pending_folder_resyncs[id_3]

      prep_ref_3 = make_ref()

      exhausted_prep =
        after_ok_3
        |> EditorState.begin_project_move(id_3, prep_ref_3)
        |> EditorState.start_preparing_project_move(id_3, prep_ref_3, mid_3, canon_b3, :prompt)
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, mid_3, new_2))
        |> ProjectMove.session_restarted(id_3, mid_3, new_2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert exhausted_prep.agent_connection.pending_folder_resyncs[id_3] == :folder_only
      refute Map.has_key?(exhausted_prep.agent_connection.project_move_attempt_seqs, ref_5)
      provisional_id_5 = "project_move:unresolved:#{id_3}:#{:erlang.ref_to_list(ref_5)}"
      refute Enum.any?(exhausted_prep.feedback.notifications.items, &(&1.id == provisional_id_5))

      assert [ok_unconfirmed_card] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 exhausted_prep.feedback.notifications
               ).items

      assert ok_unconfirmed_card.title =~
               "Moved scratch files to #{Project.collapse_home(canon_a3)}, but chat folder could not be confirmed."

      assert exhausted_prep.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_b3)} was interrupted when the chat session restarted."

      # 5. Direct Move 2 completion to canon_b3 displacing awaiting_folder {:ok, false, true} for canon_a3
      #    retires Move 1's provisional card, prunes ref_5, and emits honest scratch-moved notice.
      direct_done =
        after_ok_3
        |> EditorState.begin_project_move(id_3, prep_ref_3)
        |> ProjectMove.receive_event(
          {:moved, id_3, canon_b3, {:tool, id_3}, prep_ref_3, mid_3, 0,
           {:ok, canon_b3, false, false}}
        )

      refute Map.has_key?(direct_done.agent_connection.project_move_attempt_seqs, ref_5)
      assert direct_done.agent_connection.pending_folder_resyncs == %{}
      assert direct_done.feedback.notifications.items == []
      assert {:ok, %{project_root: ^canon_b3}} = Conversations.fetch(direct_done, id_3)

      assert direct_done.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a3)}; chat remains in #{Project.collapse_home(canon_b3)}."
    end

    test "requires replacement folder report after old session announces A before restart and resolves accurately when replacement reports B",
         %{tmp_dir: dir} do
      parent = self()

      # Ordering A: worker finishes after replacement read fails with nil; cached A is NOT treated as confirmed.
      id_1 = "session-require-rep-nil-#{System.unique_integer([:positive])}"
      {:scratch, scratch_1} = WorkingFolder.scratch(id_1)
      proj_a1 = Path.join(dir, "req-rep-a1-#{System.unique_integer([:positive])}")
      proj_b1 = Path.join(dir, "req-rep-b1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a1, ".git"))
      File.mkdir_p!(Path.join(proj_b1, ".git"))
      {:ok, canon_a1} = Minga.Project.Root.canonical_path(proj_a1)
      {:ok, canon_b1} = Minga.Project.Root.canonical_path(proj_b1)
      File.mkdir_p!(scratch_1)
      File.write!(Path.join(scratch_1, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_1) end)

      old_1 =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_1}, :block_cwf_success) end)

      on_exit(fn -> send(old_1, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> ProjectMove.handle_tool_request(id_1, canon_a1, old_1)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_a1}}

      # Old Session commits and broadcasts A right before restarting.
      announced_1 =
        ProjectMove.working_folder_changed(in_flight_1, old_1, id_1, {:project, canon_a1})

      assert {:ok, %{project_root: ^canon_a1}} = Conversations.fetch(announced_1, id_1)

      new_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b1}, :nil_always) end)
      on_exit(fn -> send(new_1, :stop) end)

      exhausted_1 =
        announced_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert EditorState.folder_unconfirmed?(exhausted_1, id_1)

      # Worker completes after exhaustion: must NOT claim chat moved to A!
      send(old_1, :unblock_cwf)
      after_worker_1 = await_editor_move_event(exhausted_1)

      refute after_worker_1.shell_runtime.state.notice.message =~ "Moved chat"

      assert after_worker_1.shell_runtime.state.notice.message =~
               "chat folder is still unconfirmed"

      assert {:awaiting_folder, ^ref_1, ^canon_a1, {:ok, false, true}} =
               after_worker_1.agent_connection.pending_folder_resyncs[id_1]

      # Replacement later reports B: updates conversation to B and announces scratch A + chat B.
      resolved_1 =
        ProjectMove.working_folder_changed(after_worker_1, new_1, id_1, {:project, canon_b1})

      refute EditorState.folder_unconfirmed?(resolved_1, id_1)
      assert resolved_1.agent_connection.pending_folder_resyncs == %{}
      assert {:ok, %{project_root: ^canon_b1}} = Conversations.fetch(resolved_1, id_1)
      assert resolved_1.feedback.notifications.items == []

      assert resolved_1.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a1)}; chat remains in #{Project.collapse_home(canon_b1)}."

      # Ordering B: worker finishes BEFORE replacement returns {:unavailable, :none};
      # {:unavailable, :none} clears stale cached A without confirming, then replacement reports B.
      id_2 = "session-require-rep-unavail-#{System.unique_integer([:positive])}"
      {:scratch, scratch_2} = WorkingFolder.scratch(id_2)
      proj_a2 = Path.join(dir, "req-rep-a2-#{System.unique_integer([:positive])}")
      proj_b2 = Path.join(dir, "req-rep-b2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a2, ".git"))
      File.mkdir_p!(Path.join(proj_b2, ".git"))
      {:ok, canon_a2} = Minga.Project.Root.canonical_path(proj_a2)
      {:ok, canon_b2} = Minga.Project.Root.canonical_path(proj_b2)
      File.mkdir_p!(scratch_2)
      File.write!(Path.join(scratch_2, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_2) end)

      old_2 =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_2}, :block_cwf_success) end)

      on_exit(fn -> send(old_2, :stop) end)

      prompted_2 =
        make_state(dir)
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> ProjectMove.handle_tool_request(id_2, canon_a2, old_2)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_a2}}

      announced_2 =
        ProjectMove.working_folder_changed(in_flight_2, old_2, id_2, {:project, canon_a2})

      new_2 =
        spawn(fn -> blocking_session_loop(parent, {:project, canon_b2}, :unavailable_always) end)

      on_exit(fn -> send(new_2, :stop) end)

      restarted_2 =
        announced_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2, max_reconcile_retries: 0)

      # Hold reconcile reply so worker resolves first while restart is pending.
      reconcile_msg_2 =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_2, ^new_2, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for {:unavailable, :none}")
        end

      send(old_2, :unblock_cwf)
      after_worker_2 = await_editor_move_event(restarted_2)

      exhausted_2 = ProjectMove.receive_event(after_worker_2, reconcile_msg_2)

      assert EditorState.folder_unconfirmed?(exhausted_2, id_2)
      assert {:ok, %{project_root: nil}} = Conversations.fetch(exhausted_2, id_2)
      refute exhausted_2.shell_runtime.state.notice.message =~ "Moved chat"
      assert exhausted_2.shell_runtime.state.notice.message =~ "chat folder is still unconfirmed"

      assert {:awaiting_folder, ^ref_2, ^canon_a2, {:ok, false, true}} =
               exhausted_2.agent_connection.pending_folder_resyncs[id_2]

      send(new_2, :recover_folder)

      resolved_2 =
        exhausted_2
        |> ProjectMove.resync_pending_folder(id_2)
        |> await_editor_move_event()

      refute EditorState.folder_unconfirmed?(resolved_2, id_2)
      assert resolved_2.agent_connection.pending_folder_resyncs == %{}
      assert {:ok, %{project_root: ^canon_b2}} = Conversations.fetch(resolved_2, id_2)
      assert resolved_2.feedback.notifications.items == []

      assert resolved_2.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a2)}; chat remains in #{Project.collapse_home(canon_b2)}."

      # Ordering C: {:committed_with_error, A, reason} arrives after old session announced A and
      # restarted to new_3 holding B. Early publish must emit a provisional card (published? = false),
      # NOT "Moved chat to A", and update accurately when new_3 reports B.
      id_3 = "session-require-rep-err-#{System.unique_integer([:positive])}"
      {:scratch, scratch_3} = WorkingFolder.scratch(id_3)
      proj_a3 = Path.join(dir, "req-rep-a3-#{System.unique_integer([:positive])}")
      proj_b3 = Path.join(dir, "req-rep-b3-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a3, ".git"))
      File.mkdir_p!(Path.join(proj_b3, ".git"))
      {:ok, canon_a3} = Minga.Project.Root.canonical_path(proj_a3)
      {:ok, canon_b3} = Minga.Project.Root.canonical_path(proj_b3)
      File.mkdir_p!(scratch_3)
      File.write!(Path.join(scratch_3, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_3) end)

      old_3 =
        spawn(fn ->
          blocking_session_loop(parent, {:scratch, scratch_3}, :commit_then_collide_and_block)
        end)

      on_exit(fn -> send(old_3, :stop) end)

      prompted_3 =
        make_state(dir)
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> ProjectMove.handle_tool_request(id_3, canon_a3, old_3)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      {ref_3, _epoch_3} = Map.fetch!(in_flight_3.agent_connection.project_move_requests, id_3)
      assert_receive {:change_working_folder_blocked, _w3, {:project, ^canon_a3}}

      announced_3 =
        ProjectMove.working_folder_changed(in_flight_3, old_3, id_3, {:project, canon_a3})

      new_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b3}, false) end)
      on_exit(fn -> send(new_3, :stop) end)

      restarted_3 =
        announced_3
        |> Conversations.update(id_3, &Conversation.refresh_session_pid(&1, old_3, new_3))
        |> ProjectMove.session_restarted(id_3, old_3, new_3, max_reconcile_retries: 0)

      reconcile_msg_3 =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_3, ^new_3, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for new_3")
        end

      send(old_3, :unblock_cwf)
      after_err_3 = await_editor_move_event(restarted_3)

      assert {:ok,
              {_id, _mon, _src, ^canon_a3,
               {:resolved, {:committed_with_error, ^canon_a3, _}, false}}} =
               EditorState.fetch_scratch_transfer_watch(after_err_3, ref_3)

      assert [%{title: provisional_err_title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 after_err_3.feedback.notifications
               ).items

      assert provisional_err_title =~ "waiting to confirm chat folder"
      refute provisional_err_title =~ "Moved chat"

      resolved_3 = ProjectMove.receive_event(after_err_3, reconcile_msg_3)

      refute EditorState.folder_unconfirmed?(resolved_3, id_3)
      assert {:ok, %{project_root: ^canon_b3}} = Conversations.fetch(resolved_3, id_3)

      assert [final_err_card_3] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 resolved_3.feedback.notifications
               ).items

      assert final_err_card_3.repeat_count == 1

      assert final_err_card_3.title =~
               "Earlier move to #{Project.collapse_home(canon_a3)} could not move scratch files"

      assert final_err_card_3.title =~ "chat remains in #{Project.collapse_home(canon_b3)}"
      refute final_err_card_3.title =~ "Moved chat"
      refute final_err_card_3.title =~ "waiting to confirm chat folder"
    end

    test "retains accepted scratch transfer outcome across change_working_folder timeout and reports unmoved scratch when Session later commits",
         %{tmp_dir: dir} do
      parent = self()

      # 1. Timeout arrives BEFORE Session broadcasts working_folder_changed.
      id_1 = "session-timeout-before-broadcast-#{System.unique_integer([:positive])}"
      {:scratch, scratch_1} = WorkingFolder.scratch(id_1)
      proj_1 = Path.join(dir, "timeout-proj1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_1)
      File.write!(Path.join(scratch_1, "proto.ex"), "defmodule TimeoutProto do end")
      on_exit(fn -> File.rm_rf(scratch_1) end)

      session_1 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_1}, false) end)
      on_exit(fn -> send(session_1, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id_1, session_1)
        |> ConversationWorkflow.open(id_1)
        |> ProjectMove.handle_tool_request(id_1, canon_1, session_1)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      # Arm in_flight state cleanly without consuming the :moved event from blocking_session_loop,
      # or simulate {:moved, ..., {:error, :session_timeout}} on a live in-flight request.
      send(session_1, :rearm_block)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      timed_out_1 =
        ProjectMove.receive_event(
          in_flight_1,
          {:moved, id_1, canon_1, :tool, ref_1, session_1, 0, {:error, :session_timeout}}
        )

      assert timed_out_1.agent_connection.in_flight_project_moves == %{}
      assert timed_out_1.agent_connection.project_move_requests == %{}

      assert {^ref_1, ^canon_1, :unmoved} =
               timed_out_1.agent_connection.early_exit_scratch_checks[id_1]

      assert timed_out_1.shell_runtime.state.notice.message =~
               "scratch files were not moved and remain in Scratch"

      # Later Session commits and broadcasts working_folder_changed: reports chat moved & scratch unmoved.
      confirmed_1 =
        ProjectMove.working_folder_changed(timed_out_1, session_1, id_1, {:project, canon_1})

      assert confirmed_1.agent_connection.early_exit_scratch_checks == %{}
      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(confirmed_1, id_1)
      assert File.exists?(Path.join(scratch_1, "proto.ex"))
      refute File.exists?(Path.join(canon_1, "proto.ex"))

      expected_msg_1 =
        "Moved chat to #{Project.collapse_home(canon_1)}, but scratch files were not moved and remain in Scratch."

      assert confirmed_1.shell_runtime.state.notice.message == expected_msg_1

      assert [card_1] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 confirmed_1.feedback.notifications
               ).items

      assert card_1.title == expected_msg_1
      assert card_1.repeat_count == 1

      # 2. Timeout arrives AFTER Session already committed and broadcast working_folder_changed.
      id_2 = "session-timeout-after-broadcast-#{System.unique_integer([:positive])}"
      {:scratch, scratch_2} = WorkingFolder.scratch(id_2)
      proj_2 = Path.join(dir, "timeout-proj2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_2)
      File.write!(Path.join(scratch_2, "proto2.ex"), "defmodule TimeoutProto2 do end")
      on_exit(fn -> File.rm_rf(scratch_2) end)

      session_2 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_2}, true) end)
      on_exit(fn -> send(session_2, :stop) end)

      prompted_2 =
        make_state(dir)
        |> attach_session(id_2, session_2)
        |> ConversationWorkflow.open(id_2)
        |> ProjectMove.handle_tool_request(id_2, canon_2, session_2)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_2}}

      broadcast_first =
        ProjectMove.working_folder_changed(in_flight_2, session_2, id_2, {:project, canon_2})

      timed_out_2 =
        ProjectMove.receive_event(
          broadcast_first,
          {:moved, id_2, canon_2, :tool, ref_2, session_2, 0, {:error, :session_timeout}}
        )

      assert timed_out_2.agent_connection.early_exit_scratch_checks == %{}

      expected_msg_2 =
        "Moved chat to #{Project.collapse_home(canon_2)}, but scratch files were not moved and remain in Scratch."

      assert timed_out_2.shell_runtime.state.notice.message == expected_msg_2
      assert File.exists?(Path.join(scratch_2, "proto2.ex"))
      assert [card_2] = timed_out_2.feedback.notifications.items
      assert card_2.title == expected_msg_2
    end

    test "timeout followed by rollback settles via scheduled reconciliation and chat activation resync without hanging",
         %{tmp_dir: dir} do
      parent = self()
      id_1 = "session-timeout-rollback-#{System.unique_integer([:positive])}"
      {:scratch, scratch_1} = WorkingFolder.scratch(id_1)
      proj_1 = Path.join(dir, "timeout-rollback-1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_1)
      File.write!(Path.join(scratch_1, "proto.ex"), "defmodule RollbackProto do end")
      on_exit(fn -> File.rm_rf(scratch_1) end)

      session_1 =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_1}, false) end)

      on_exit(fn -> send(session_1, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id_1, session_1)
        |> ConversationWorkflow.open(id_1)
        |> ProjectMove.handle_tool_request(id_1, canon_1, session_1)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(session_1, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      # Simulate timeout while Session stayed on {:scratch, scratch_1} (rollback) and initially
      # returns nil for folder reads before recovering on chat activation.
      timed_out =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id_1, canon_1, :tool, ref_1, session_1, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert {:timeout_pending, ^ref_1, ^canon_1, true} =
               timed_out.agent_connection.pending_folder_resyncs[id_1]

      assert {^ref_1, ^canon_1, :unmoved} =
               timed_out.agent_connection.early_exit_scratch_checks[id_1]

      assert timed_out.shell_runtime.state.notice.message =~ "remain in Scratch"

      assert timed_out.shell_runtime.state.notice.message =~
               "Reopen this chat to check its folder."

      assert [exhausted_card] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 timed_out.feedback.notifications
               ).items

      assert exhausted_card.title =~ "remain in Scratch"
      assert exhausted_card.title =~ "Reopen this chat to check its folder."

      # Recover folder read on session_1 -> ConversationWorkflow.open triggers resync_pending_folder at :842!
      send(session_1, :recover_folder)

      settled =
        timed_out
        |> ConversationWorkflow.open(id_1)
        |> await_editor_move_event()

      assert settled.agent_connection.pending_folder_resyncs == %{}
      assert settled.agent_connection.early_exit_scratch_checks == %{}
      assert settled.feedback.notifications.items == []
      assert {:ok, %{project_root: nil}} = Conversations.fetch(settled, id_1)
      assert File.exists?(Path.join(scratch_1, "proto.ex"))

      assert settled.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_1)} timed out; chat stayed in Scratch and scratch files remain in Scratch."
    end

    test "timeout delivered after Session restart retains unmoved scratch outcome across both late commit and rollback",
         %{tmp_dir: dir} do
      parent = self()

      # 1. Restart BEFORE {:session_timeout} arrives, followed by late commit on replacement.
      id_1 = "session-timeout-after-restart-commit-#{System.unique_integer([:positive])}"
      {:scratch, scratch_1} = WorkingFolder.scratch(id_1)
      proj_1 = Path.join(dir, "timeout-rst-1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_1)
      File.write!(Path.join(scratch_1, "proto.ex"), "scratch")
      on_exit(fn -> File.rm_rf(scratch_1) end)

      old_1 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_1}, true) end)
      on_exit(fn -> send(old_1, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> ProjectMove.handle_tool_request(id_1, canon_1, old_1)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      new_1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_1}, false) end)
      on_exit(fn -> send(new_1, :stop) end)

      restarted_1 =
        in_flight_1
        |> Conversations.update(id_1, &Conversation.refresh_session_pid(&1, old_1, new_1))
        |> ProjectMove.session_restarted(id_1, old_1, new_1, max_reconcile_retries: 0)

      reconcile_msg_1 =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_1, ^new_1, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for new_1")
        end

      # Timeout arrives from old_1 while restart_pending holds ref_1.
      after_timeout_1 =
        ProjectMove.receive_event(
          restarted_1,
          {:moved, id_1, canon_1, :tool, ref_1, old_1, 0, {:error, :session_timeout}}
        )

      committed_after_restart = ProjectMove.receive_event(after_timeout_1, reconcile_msg_1)

      expected_1 =
        "Moved chat to #{Project.collapse_home(canon_1)}, but scratch files were not moved and remain in Scratch."

      assert committed_after_restart.shell_runtime.state.notice.message == expected_1
      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(committed_after_restart, id_1)
      assert [card_1] = committed_after_restart.feedback.notifications.items
      assert card_1.title == expected_1

      # 2. Restart -> read exhausts -> timeout arrives -> replacement settles on rollback {:scratch, _}.
      id_2 = "session-timeout-after-restart-rollback-#{System.unique_integer([:positive])}"
      {:scratch, scratch_2} = WorkingFolder.scratch(id_2)
      proj_2 = Path.join(dir, "timeout-rst-2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_2)
      File.write!(Path.join(scratch_2, "proto2.ex"), "scratch2")
      on_exit(fn -> File.rm_rf(scratch_2) end)

      old_2 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_2}, true) end)
      on_exit(fn -> send(old_2, :stop) end)

      prompted_2 =
        make_state(dir)
        |> attach_session(id_2, old_2)
        |> ConversationWorkflow.open(id_2)
        |> ProjectMove.handle_tool_request(id_2, canon_2, old_2)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_2}}

      new_2 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_2}, :nil_always) end)
      on_exit(fn -> send(new_2, :stop) end)

      exhausted_2 =
        in_flight_2
        |> Conversations.update(id_2, &Conversation.refresh_session_pid(&1, old_2, new_2))
        |> ProjectMove.session_restarted(id_2, old_2, new_2, max_reconcile_retries: 0)
        |> await_editor_move_event()

      after_timeout_2 =
        exhausted_2
        |> ProjectMove.receive_event(
          {:moved, id_2, canon_2, :tool, ref_2, old_2, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert {:timeout_pending, ^ref_2, ^canon_2, true} =
               after_timeout_2.agent_connection.pending_folder_resyncs[id_2]

      assert {^ref_2, ^canon_2, :unmoved} =
               after_timeout_2.agent_connection.early_exit_scratch_checks[id_2]

      send(new_2, :recover_folder)

      rolled_back_2 =
        after_timeout_2
        |> ConversationWorkflow.open(id_2)
        |> await_editor_move_event()

      assert rolled_back_2.agent_connection.pending_folder_resyncs == %{}
      assert rolled_back_2.agent_connection.early_exit_scratch_checks == %{}
      assert rolled_back_2.feedback.notifications.items == []
      assert {:ok, %{project_root: nil}} = Conversations.fetch(rolled_back_2, id_2)

      assert rolled_back_2.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_2)} timed out; chat stayed in Scratch and scratch files remain in Scratch."

      # 3. Timeout on an earlier watched move while another move owns pending_folder_resyncs and
      # early_exit_scratch_checks leaves both intact and emits a non-provisional timeout card.
      other_ref = make_ref()
      other_target = Path.join(dir, "other-claimed-target")
      prior_early_ref = make_ref()
      prior_early_target = Path.join(dir, "prior-early-target")

      seeded_busy_resync =
        exhausted_2
        |> EditorState.put_pending_folder_resync(
          id_2,
          {:awaiting_folder, other_ref, other_target, {:ok, false, true}}
        )
        |> EditorState.put_early_exit_scratch_check(
          id_2,
          prior_early_ref,
          prior_early_target,
          :unmoved
        )
        |> elem(1)
        |> ProjectMove.receive_event(
          {:moved, id_2, canon_2, :tool, ref_2, old_2, 0, {:error, :session_timeout}}
        )

      assert {:awaiting_folder, ^other_ref, ^other_target, {:ok, false, true}} =
               seeded_busy_resync.agent_connection.pending_folder_resyncs[id_2]

      assert {^prior_early_ref, ^prior_early_target, :unmoved} =
               seeded_busy_resync.agent_connection.early_exit_scratch_checks[id_2]

      provisional_id_2 = "project_move:unresolved:#{id_2}:#{:erlang.ref_to_list(ref_2)}"

      refute Enum.any?(
               seeded_busy_resync.feedback.notifications.items,
               &(&1.id == provisional_id_2)
             )

      assert Enum.any?(
               seeded_busy_resync.feedback.notifications.items,
               &(&1.title =~ "timed out before moving scratch files" and
                   &1.title =~ "scratch files were not moved")
             )
    end

    test "second move timeout on the same live session preserves both attempts without claiming the chat ended",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-two-live-timeouts-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "two-to-proj1-#{System.unique_integer([:positive])}")
      proj_2 = Path.join(dir, "two-to-proj2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule TwoTimeouts do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      after_to_1 =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_1, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Start Move 2 on the same live Session (recover folder read temporarily for prepare, then park cwf).
      send(session, :recover_folder)

      prompted_2 =
        after_to_1
        |> ProjectMove.handle_tool_request(id, canon_2, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_2}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_2, :tool, ref_2, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Live Session is still alive: NEVER say "ended"! Both attempts retain evidence
      # and update their waiting cards with recheck guidance once reads exhaust.
      refute after_to_2.shell_runtime.state.notice.message =~ "before the chat session ended"

      built_cards =
        MingaEditor.RenderModel.UI.NotificationsBuilder.build(after_to_2.feedback.notifications).items

      refute Enum.any?(
               built_cards,
               &(&1.title =~ "before the chat session ended" or
                   &1.body =~ "before the chat session ended")
             )

      assert Enum.any?(
               built_cards,
               &(&1.title =~ "two-to-proj1" and
                   &1.title =~ "Reopen this chat to check its folder.")
             )

      assert [{^ref_1, ^canon_1, :unmoved}] =
               after_to_2.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               after_to_2.agent_connection.retained_timeout_resyncs[id]

      assert {^ref_2, ^canon_2, :unmoved} =
               after_to_2.agent_connection.early_exit_scratch_checks[id]

      assert {:timeout_pending, ^ref_2, ^canon_2, true} =
               after_to_2.agent_connection.pending_folder_resyncs[id]

      # If Session later broadcasts canon_1 (Move 1 committed, Move 2 did not), Move 1 reports
      # accurately and Move 2 settles cleanly with zero stale provisional cards.
      confirmed_1 =
        ProjectMove.working_folder_changed(after_to_2, session, id, {:project, canon_1})

      assert confirmed_1.agent_connection.early_exit_scratch_checks == %{}
      assert confirmed_1.agent_connection.retained_early_exit_scratch_checks == %{}
      assert confirmed_1.agent_connection.pending_folder_resyncs == %{}
      assert confirmed_1.agent_connection.retained_timeout_resyncs == %{}
      assert {:ok, %{project_root: ^canon_1}} = Conversations.fetch(confirmed_1, id)

      expected_1 =
        "Moved chat to #{Project.collapse_home(canon_1)}, but scratch files were not moved and remain in Scratch."

      assert confirmed_1.shell_runtime.state.notice.message == expected_1
      assert [card] = confirmed_1.feedback.notifications.items
      assert card.title == expected_1
      refute card.title =~ "before the chat session ended"
    end

    test "displacing an unconfirmed {:retired_executing, ..., true} resync with a move timeout never labels it timed out or unmoved",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-retired-displaced-by-timeout-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "retired-disp-1-#{System.unique_integer([:positive])}")
      proj_2 = Path.join(dir, "retired-disp-2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule RetiredDisplaced do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_1, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      # Restart and exhaust folder reads so Move 1 lands in {:retired_executing, ref_1, canon_1, true}.
      new_session =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, :nil_always) end)

      on_exit(fn -> send(new_session, :stop) end)

      exhausted_1 =
        in_flight_1
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, new_session)
        )
        |> ProjectMove.session_restarted(id, old_session, new_session, max_reconcile_retries: 0)
        |> await_editor_move_event()

      assert {:retired_executing, ^ref_1, ^canon_1, true} =
               exhausted_1.agent_connection.pending_folder_resyncs[id]

      # Move 2 prepares cleanly (recover folder temporarily) then times out while moving scratch files.
      send(new_session, :recover_folder)

      prompted_2 =
        exhausted_1
        |> ProjectMove.handle_tool_request(id, canon_2, new_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(new_session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_2}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_2, :tool, ref_2, new_session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Move 1 must NOT be retained as a timed-out :unmoved entry or ever claim "timed out" / "were not moved".
      assert Map.get(after_to_2.agent_connection.retained_timeout_resyncs, id, []) == []

      assert {:timeout_pending, ^ref_2, ^canon_2, true} =
               after_to_2.agent_connection.pending_folder_resyncs[id]

      built_cards =
        MingaEditor.RenderModel.UI.NotificationsBuilder.build(after_to_2.feedback.notifications).items

      move_1_cards = Enum.filter(built_cards, &(&1.title =~ "retired-disp-1"))
      assert [move_1_card] = move_1_cards
      assert move_1_card.title =~ "Could not confirm whether chat or scratch files moved"
      assert move_1_card.title =~ "before a newer move superseded it"
      refute move_1_card.title =~ "timed out"
      refute move_1_card.title =~ "were not moved and remain in Scratch"

      # Even if Move 2 later confirms rollback to Scratch, Move 1 never reports timeout wording.
      rolled_back =
        ProjectMove.working_folder_changed(
          after_to_2,
          new_session,
          id,
          {:scratch, scratch_dir}
        )

      refute rolled_back.shell_runtime.state.notice.message =~ "retired-disp-1"
    end

    test "late timeout arriving after a newer move committed names the newer project instead of claiming the chat stayed in Scratch",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-late-timeout-after-move-b-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "late-to-proj-a-#{System.unique_integer([:positive])}")
      proj_b = Path.join(dir, "late-to-proj-b-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule LateTimeoutAfterB do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      # Move A starts on old_session, then restarts onto new_session holding Scratch initially.
      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_a =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

      new_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(new_session, :stop) end)

      reconciled =
        in_flight_a
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, new_session)
        )
        |> ProjectMove.session_restarted(id, old_session, new_session)
        |> await_editor_move_event()

      # Move B commits canon_b on new_session before Move A's timeout arrives.
      send(new_session, :recover_folder)

      prompted_b =
        reconciled
        |> ProjectMove.handle_tool_request(id, canon_b, new_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      after_b =
        MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_b), ctx_b)
        |> await_editor_move_event()

      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(after_b, id)
      refute EditorState.folder_unconfirmed?(after_b, id)

      # Now Move A's :session_timeout arrives: must name canon_b, NEVER "chat stayed in Scratch"!
      after_late_timeout =
        ProjectMove.receive_event(
          after_b,
          {:moved, id, canon_a, :tool, ref_a, old_session, 0, {:error, :session_timeout}}
        )

      expected =
        "Move to #{Project.collapse_home(canon_a)} timed out; chat remains in #{Project.collapse_home(canon_b)} and scratch files remain in Scratch."

      assert after_late_timeout.shell_runtime.state.notice.message == expected
      refute after_late_timeout.shell_runtime.state.notice.message =~ "chat stayed in Scratch"
      assert after_late_timeout.feedback.notifications.items == []

      # When folder is unconfirmed (a restart's folder read returns nil while a retired
      # {:timeout_unmoved, _} watch is buffered), report only that this attempt did not
      # transfer the files without claiming "chat stayed in Scratch".
      id_c = "session-unconfirmed-to-#{System.unique_integer([:positive])}"
      {:scratch, scratch_c} = WorkingFolder.scratch(id_c)
      File.mkdir_p!(scratch_c)
      File.write!(Path.join(scratch_c, "proto_c.ex"), "defmodule UnconfirmedTimeout do end")
      on_exit(fn -> File.rm_rf(scratch_c) end)

      old_c = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_c}, true) end)
      on_exit(fn -> send(old_c, :stop) end)

      session_3 =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_c}, :nil_always) end)

      on_exit(fn -> send(session_3, :stop) end)

      prompted_c =
        make_state(dir)
        |> attach_session(id_c, old_c)
        |> ConversationWorkflow.open(id_c)
        |> ProjectMove.handle_tool_request(id_c, canon_a, old_c)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_c}}} =
               prompted_c.shell_runtime.state.modal

      in_flight_c = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_c), ctx_c)
      {ref_c, _epoch_c} = Map.fetch!(in_flight_c.agent_connection.project_move_requests, id_c)
      assert_receive {:change_working_folder_blocked, _wc, {:project, ^canon_a}}

      restarted_c =
        in_flight_c
        |> Conversations.update(id_c, &Conversation.refresh_session_pid(&1, old_c, session_3))
        |> ProjectMove.session_restarted(id_c, old_c, session_3, max_reconcile_retries: 0)

      reconcile_c =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_c, ^session_3, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for session_3")
        end

      # Timeout from old_c buffers while restart_pending holds ref_c, then unconfirmed reconcile runs.
      after_unconfirmed_to =
        restarted_c
        |> ProjectMove.receive_event(
          {:moved, id_c, canon_a, :tool, ref_c, old_c, 0, {:error, :session_timeout}}
        )
        |> ProjectMove.receive_event(reconcile_c)

      assert after_unconfirmed_to.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_a)} timed out; scratch files were not moved and remain in Scratch while confirming the chat folder."

      refute after_unconfirmed_to.shell_runtime.state.notice.message =~ "chat stayed in Scratch"
    end

    test "late timeout arriving after a newer move transferred files out of Scratch does not claim files remain in Scratch",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-late-timeout-after-transfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "late-xfer-proj-a-#{System.unique_integer([:positive])}")
      proj_b = Path.join(dir, "late-xfer-proj-b-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule LateTimeoutAfterTransfer do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_a =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

      new_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(new_session, :stop) end)

      reconciled =
        in_flight_a
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, new_session)
        )
        |> ProjectMove.session_restarted(id, old_session, new_session)
        |> await_editor_move_event()

      # Move B accepts transfer ("y") and moves proto.ex out of Scratch into canon_b.
      send(new_session, :recover_folder)

      prompted_b =
        reconciled
        |> ProjectMove.handle_tool_request(id, canon_b, new_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      after_b =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)
        |> await_editor_move_event()

      assert File.exists?(Path.join(canon_b, "proto.ex"))
      refute File.exists?(scratch_dir)
      assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(after_b, id)

      # Late timeout from Move A must report that Move A timed out without claiming files are in Scratch.
      after_late_timeout =
        ProjectMove.receive_event(
          after_b,
          {:moved, id, canon_a, :tool, ref_a, old_session, 0, {:error, :session_timeout}}
        )

      expected =
        "Move to #{Project.collapse_home(canon_a)} timed out before transferring scratch files; chat remains in #{Project.collapse_home(canon_b)}."

      assert after_late_timeout.shell_runtime.state.notice.message == expected
      refute after_late_timeout.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert after_late_timeout.feedback.notifications.items == []

      # 2. Second restart after transfer to B with nil folder read: waiting and exhausted
      # provisional timeout notices MUST NOT claim files remain in Scratch.
      session_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(session_3, :stop) end)

      restarted_2 =
        after_b
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, new_session, session_3))
        |> ProjectMove.session_restarted(id, new_session, session_3, max_reconcile_retries: 0)

      reconcile_3 =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id, ^session_3, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for session_3")
        end

      # Reconcile arrives with nil (folder_unconfirmed? stays true), then Move A timeout arrives (:3484).
      reconciled_nil = ProjectMove.receive_event(restarted_2, reconcile_3)

      # Waiting card emitted at :3484, then exhausted card emitted on async resync exhaustion:
      waiting_state =
        ProjectMove.receive_event(
          reconciled_nil,
          {:moved, id, canon_a, :tool, ref_a, old_session, 0, {:error, :session_timeout}}
        )

      assert waiting_state.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_a)} timed out before transferring scratch files while confirming the chat folder."

      refute waiting_state.shell_runtime.state.notice.message =~ "remain in Scratch"

      # Drain the scheduled resync_pending_folder (max_reconcile_retries: 1) exhaustion on :nil_always.
      exhausted_state =
        waiting_state
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert exhausted_state.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_a)} timed out before transferring scratch files and chat folder could not be confirmed. Reopen this chat to check its folder."

      refute exhausted_state.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert [card] = exhausted_state.feedback.notifications.items
      refute card.title =~ "remain in Scratch"
      assert card.title =~ "Reopen this chat to check its folder."

      # 3. Folder event confirming B after transfer (resolve_timeout_pending_on_folder)
      # settles the pending timeout without claiming files remain in Scratch.
      after_folder_b =
        ProjectMove.working_folder_changed(waiting_state, session_3, id, {:project, canon_b})

      assert after_folder_b.agent_connection.pending_folder_resyncs == %{}
      assert after_folder_b.agent_connection.early_exit_scratch_checks == %{}
      assert after_folder_b.feedback.notifications.items == []
      assert after_folder_b.shell_runtime.state.notice.message == expected
      refute after_folder_b.shell_runtime.state.notice.message =~ "remain in Scratch"

      # 4. Async folder read confirming B after exhaustion (resolve_timeout_pending_reconcile)
      # retires the exhausted card and reports chat remains in B without Scratch wording.
      send(session_3, :recover_folder)

      after_resync_b =
        exhausted_state
        |> ProjectMove.resync_pending_folder(id)
        |> await_editor_move_event()

      assert after_resync_b.agent_connection.pending_folder_resyncs == %{}
      assert after_resync_b.agent_connection.early_exit_scratch_checks == %{}
      assert after_resync_b.feedback.notifications.items == []
      assert after_resync_b.shell_runtime.state.notice.message == expected
      refute after_resync_b.shell_runtime.state.notice.message =~ "remain in Scratch"

      # 5. Terminal stop while {ref_a, canon_a, :unmoved} is pending and scratch_transferred? == true
      # must not claim scratch files remain in Scratch.
      after_stop_after_transfer = ProjectMove.session_stopped(waiting_state, id)

      assert after_stop_after_transfer.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_a)} did not transfer scratch files before the chat session ended."

      refute after_stop_after_transfer.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert [stop_card] = after_stop_after_transfer.feedback.notifications.items
      refute stop_card.title =~ "remain in Scratch"
    end

    test "follow-up chat-only move to A after timeout exhaustion clears A's stale check when files already moved to B",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-followup-chat-only-after-xfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "chatonly-xfer-a-#{System.unique_integer([:positive])}")
      proj_b = Path.join(dir, "chatonly-xfer-b-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule ChatOnlyAfterXfer do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      # Move B transfers scratch files out of Scratch, then Move A times out and exhausts reads.
      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_a =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

      session_b = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session_b, :stop) end)

      reconciled =
        in_flight_a
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, session_b)
        )
        |> ProjectMove.session_restarted(id, old_session, session_b)
        |> await_editor_move_event()

      send(session_b, :recover_folder)

      prompted_b =
        reconciled
        |> ProjectMove.handle_tool_request(id, canon_b, session_b)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      after_b =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)
        |> await_editor_move_event()

      assert EditorState.scratch_transferred?(after_b, id)
      assert File.exists?(Path.join(canon_b, "proto.ex"))
      refute File.exists?(scratch_dir)

      # Restart into session_3 that returns nil so Move A's timeout enters waiting -> exhausted.
      session_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_b}, :nil_always) end)
      on_exit(fn -> send(session_3, :stop) end)

      restarted_2 =
        after_b
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, session_b, session_3))
        |> ProjectMove.session_restarted(id, session_b, session_3, max_reconcile_retries: 0)

      reconcile_3 =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id, ^session_3, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for session_3")
        end

      exhausted_state =
        restarted_2
        |> ProjectMove.receive_event(reconcile_3)
        |> ProjectMove.receive_event(
          {:moved, id, canon_a, :tool, ref_a, old_session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert %{} != exhausted_state.agent_connection.early_exit_scratch_checks
      assert %{} != exhausted_state.agent_connection.pending_folder_resyncs
      assert [_card] = exhausted_state.feedback.notifications.items

      # Follow-up chat-only move to A ({:ok, canon_a, false, false}) while scratch_transferred? == true:
      # when working_folder_changed(canon_a) arrives BEFORE {:ok, canon_a, false, false}, the old timeout
      # check stays deferred (no premature timeout notice) and retires cleanly once the worker replies.
      send(session_3, :arm_block_cwf_success)

      in_flight_chat_only =
        exhausted_state
        |> ProjectMove.handle_tool_request(id, canon_a, session_3)
        |> await_editor_move_event()

      assert_receive {:change_working_folder_blocked, _w, {:project, ^canon_a}}

      in_flight_cleared = %{
        in_flight_chat_only
        | shell_runtime: %{
            in_flight_chat_only.shell_runtime
            | state: %{
                in_flight_chat_only.shell_runtime.state
                | notice: %{in_flight_chat_only.shell_runtime.state.notice | message: nil}
              }
          }
      }

      during_chat_only =
        ProjectMove.working_folder_changed(
          in_flight_cleared,
          session_3,
          id,
          {:project, canon_a}
        )

      assert %{} != during_chat_only.agent_connection.pending_folder_resyncs
      assert %{} != during_chat_only.agent_connection.early_exit_scratch_checks
      assert during_chat_only.shell_runtime.state.notice.message == nil

      assert during_chat_only.feedback.notifications.items ==
               in_flight_cleared.feedback.notifications.items

      send(session_3, :unblock_cwf)
      after_chat_only = await_editor_move_event(during_chat_only)

      assert after_chat_only.agent_connection.pending_folder_resyncs == %{}
      assert after_chat_only.agent_connection.early_exit_scratch_checks == %{}
      assert after_chat_only.feedback.notifications.items == []
      refute after_chat_only.shell_runtime.state.notice.message =~ "remain in Scratch"

      assert after_chat_only.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_a)}."

      # Sub-case: if working_folder_changed(canon_a) confirms the chat-only retry and the worker call
      # subsequently delivers :session_timeout, settle deferred checks and report success (not timeout).
      {ref_chat_to, _epoch_chat_to} =
        Map.fetch!(during_chat_only.agent_connection.project_move_requests, id)

      after_chat_only_timeout =
        ProjectMove.receive_event(
          during_chat_only,
          {:moved, id, canon_a, :tool, ref_chat_to, session_3, 0, {:error, :session_timeout}}
        )

      assert after_chat_only_timeout.agent_connection.pending_folder_resyncs == %{}
      assert after_chat_only_timeout.agent_connection.early_exit_scratch_checks == %{}
      assert after_chat_only_timeout.feedback.notifications.items == []

      assert after_chat_only_timeout.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_a)}."

      refute after_chat_only_timeout.shell_runtime.state.notice.message =~ "Could not move chat"
      refute after_chat_only_timeout.shell_runtime.state.notice.message =~ "timed out"
    end

    test "delayed timeout on surviving watch after transfer to B and terminal session stop does not claim files remain in Scratch and cleans up state",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-stop-before-late-timeout-after-xfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "stop-xfer-a-#{System.unique_integer([:positive])}")
      proj_b = Path.join(dir, "stop-xfer-b-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule StopBeforeLateTimeout do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_a =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

      session_b = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session_b, :stop) end)

      reconciled =
        in_flight_a
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, session_b)
        )
        |> ProjectMove.session_restarted(id, old_session, session_b)
        |> await_editor_move_event()

      send(session_b, :recover_folder)

      prompted_b =
        reconciled
        |> ProjectMove.handle_tool_request(id, canon_b, session_b)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      after_b =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)
        |> await_editor_move_event()

      assert EditorState.scratch_transferred?(after_b, id)
      assert File.exists?(Path.join(canon_b, "proto.ex"))
      refute File.exists?(scratch_dir)

      # Terminal stop while ref_a's watch survives must preserve transfer state until ref_a settles.
      stopped_b =
        after_b
        |> Conversations.ended(id, {:idle, :unavailable})
        |> ProjectMove.session_stopped(id)

      assert EditorState.scratch_transferred?(stopped_b, id)

      after_late_timeout =
        ProjectMove.receive_event(
          stopped_b,
          {:moved, id, canon_a, :tool, ref_a, old_session, 0, {:error, :session_timeout}}
        )

      assert after_late_timeout.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_a)} did not transfer scratch files before the chat session ended."

      refute after_late_timeout.shell_runtime.state.notice.message =~ "remain in Scratch"

      Enum.each(after_late_timeout.feedback.notifications.items, fn card ->
        refute card.title =~ "remain in Scratch"
      end)

      assert File.exists?(Path.join(canon_b, "proto.ex"))
      refute File.exists?(scratch_dir)
      refute EditorState.scratch_transferred?(after_late_timeout, id)
    end

    test "late timeout arriving after a successful same-destination retry transferred files does not replace the success notice",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-same-dest-retry-late-timeout-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "same-dest-retry-a-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule SameDestRetryTimeout do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_session, :stop) end)

      prompted_1 =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_a}}

      new_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(new_session, :stop) end)

      reconciled =
        in_flight_1
        |> Conversations.update(
          id,
          &Conversation.refresh_session_pid(&1, old_session, new_session)
        )
        |> ProjectMove.session_restarted(id, old_session, new_session)
        |> await_editor_move_event()

      # Replacement session retries targeting the SAME destination canon_a and transfers scratch files.
      send(new_session, :recover_folder)

      prompted_2 =
        reconciled
        |> ProjectMove.handle_tool_request(id, canon_a, new_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      after_retry =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
        |> await_editor_move_event()

      assert File.exists?(Path.join(canon_a, "proto.ex"))
      refute File.exists?(scratch_dir)
      assert {:ok, %{project_root: ^canon_a}} = Conversations.fetch(after_retry, id)
      success_notice = after_retry.shell_runtime.state.notice.message
      assert success_notice =~ "Moved chat and scratch files"

      # Late timeout from the first attempt targeting canon_a must not overwrite the success notice.
      after_late_timeout =
        ProjectMove.receive_event(
          after_retry,
          {:moved, id, canon_a, :tool, ref_1, old_session, 0, {:error, :session_timeout}}
        )

      assert after_late_timeout.shell_runtime.state.notice.message == success_notice
      refute after_late_timeout.shell_runtime.state.notice.message =~ "timed out"
      refute after_late_timeout.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert after_late_timeout.feedback.notifications.items == []
      assert File.exists?(Path.join(canon_a, "proto.ex"))
    end

    test "buffered watched timeout reconciled after an external folder update and prior scratch transfer does not emit a stale failure card",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-buffered-stale-timeout-reconcile-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "buf-stale-a-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule BufStaleTimeout do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_s = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, true) end)
      on_exit(fn -> send(old_s, :stop) end)
      new_s = spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, false) end)
      on_exit(fn -> send(new_s, :stop) end)

      prompted =
        make_state(dir)
        |> attach_session(id, old_s)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, old_s)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
               prompted.shell_runtime.state.modal

      in_flight = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
      {ref_1, _epoch_1} = Map.fetch!(in_flight.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_a}}

      restarted =
        in_flight
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_s, new_s))
        |> ProjectMove.session_restarted(id, old_s, new_s)

      reconcile_msg =
        receive do
          {:project_move_event, {:session_restarted_reconciled, ^id, ^new_s, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for new_s")
        end

      # Prior transfer already happened, ref_1 timeout buffers while restart_pending holds ref_1,
      # and an external working_folder_changed(canon_a) bumps confirmed_folder_seq (stale_folder? == true)
      # before reconcile_msg arrives.
      after_reconcile =
        restarted
        |> EditorState.mark_scratch_transferred(id)
        |> ProjectMove.receive_event(
          {:moved, id, canon_a, :tool, ref_1, old_s, 0, {:error, :session_timeout}}
        )
        |> ProjectMove.working_folder_changed(new_s, id, {:project, canon_a})
        |> ProjectMove.receive_event(reconcile_msg)

      assert after_reconcile.feedback.notifications.items == []
      refute after_reconcile.shell_runtime.state.notice.message =~ "Earlier move attempt"
      refute after_reconcile.shell_runtime.state.notice.message =~ "remain in Scratch"
    end

    test "plain chat-only move timeout reconciles cleanly across both folder-event and timeout delivery orders",
         %{tmp_dir: dir} do
      parent = self()
      proj_x = Path.join(dir, "chatonly-src-#{System.unique_integer([:positive])}")
      proj_y = Path.join(dir, "chatonly-dst-y-#{System.unique_integer([:positive])}")
      proj_z = Path.join(dir, "chatonly-dst-z-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_x, ".git"))
      File.mkdir_p!(Path.join(proj_y, ".git"))
      File.mkdir_p!(Path.join(proj_z, ".git"))
      {:ok, canon_x} = Minga.Project.Root.canonical_path(proj_x)
      {:ok, canon_y} = Minga.Project.Root.canonical_path(proj_y)
      {:ok, canon_z} = Minga.Project.Root.canonical_path(proj_z)

      # 1. :session_timeout arrives first, then working_folder_changed confirms destination.
      id_1 = "session-chatonly-to-then-folder-#{System.unique_integer([:positive])}"
      s1 = spawn(fn -> blocking_session_loop(parent, {:project, canon_x}, false) end)
      on_exit(fn -> send(s1, :stop) end)

      send(s1, :arm_park_cwf_nil)

      in_flight_1 =
        make_state(dir)
        |> attach_session(id_1, s1)
        |> Conversations.update(id_1, &Conversation.in_project(&1, canon_x))
        |> ConversationWorkflow.open(id_1)
        |> ProjectMove.handle_tool_request(id_1, canon_y, s1)
        |> await_editor_move_event()

      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id_1)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_y}}

      timed_out_1 =
        ProjectMove.receive_event(
          in_flight_1,
          {:moved, id_1, canon_y, :tool, ref_1, s1, 0, {:error, :session_timeout}}
        )

      assert {:timeout_pending, ^ref_1, ^canon_y, false} =
               timed_out_1.agent_connection.pending_folder_resyncs[id_1]

      assert timed_out_1.agent_connection.early_exit_scratch_checks == %{}

      assert timed_out_1.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_y)} timed out while confirming the chat folder."

      refute timed_out_1.shell_runtime.state.notice.message =~ "Scratch"
      assert [_waiting_card] = timed_out_1.feedback.notifications.items

      confirmed_1 =
        timed_out_1
        |> ProjectMove.working_folder_changed(s1, id_1, {:project, canon_y})
        |> await_editor_move_event()

      assert confirmed_1.agent_connection.pending_folder_resyncs == %{}
      assert confirmed_1.feedback.notifications.items == []
      assert {:ok, %{project_root: ^canon_y}} = Conversations.fetch(confirmed_1, id_1)

      assert confirmed_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_y)}."

      refute confirmed_1.shell_runtime.state.notice.message =~ "timed out"
      refute confirmed_1.shell_runtime.state.notice.message =~ "Scratch"

      # 2. :session_timeout first, then async folder reconciliation confirms rollback (stayed in canon_x).
      id_2 = "session-chatonly-to-then-rollback-#{System.unique_integer([:positive])}"
      s2 = spawn(fn -> blocking_session_loop(parent, {:project, canon_x}, false) end)
      on_exit(fn -> send(s2, :stop) end)

      send(s2, :arm_park_cwf_nil)

      in_flight_2 =
        make_state(dir)
        |> attach_session(id_2, s2)
        |> Conversations.update(id_2, &Conversation.in_project(&1, canon_x))
        |> ConversationWorkflow.open(id_2)
        |> ProjectMove.handle_tool_request(id_2, canon_z, s2)
        |> await_editor_move_event()

      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id_2)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_z}}

      exhausted_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id_2, canon_z, :tool, ref_2, s2, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert exhausted_2.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_z)} timed out and chat folder could not be confirmed. Reopen this chat to check its folder."

      refute exhausted_2.shell_runtime.state.notice.message =~ "Scratch"
      assert [exhausted_card] = exhausted_2.feedback.notifications.items
      refute exhausted_card.title =~ "Scratch"

      send(s2, :recover_folder)

      rolled_back_2 =
        exhausted_2
        |> ProjectMove.resync_pending_folder(id_2)
        |> await_editor_move_event()

      assert rolled_back_2.agent_connection.pending_folder_resyncs == %{}
      assert rolled_back_2.feedback.notifications.items == []
      assert {:ok, %{project_root: ^canon_x}} = Conversations.fetch(rolled_back_2, id_2)

      assert rolled_back_2.shell_runtime.state.notice.message ==
               "Move to #{Project.collapse_home(canon_z)} timed out; chat remains in #{Project.collapse_home(canon_x)}."

      refute rolled_back_2.shell_runtime.state.notice.message =~ "Scratch"

      # 3. working_folder_changed confirms destination first, then :session_timeout arrives.
      id_3 = "session-chatonly-folder-then-to-#{System.unique_integer([:positive])}"
      s3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_x}, false) end)
      on_exit(fn -> send(s3, :stop) end)

      send(s3, :arm_block_cwf_success)

      in_flight_3 =
        make_state(dir)
        |> attach_session(id_3, s3)
        |> Conversations.update(id_3, &Conversation.in_project(&1, canon_x))
        |> ConversationWorkflow.open(id_3)
        |> ProjectMove.handle_tool_request(id_3, canon_z, s3)
        |> await_editor_move_event()

      {ref_3, _epoch_3} = Map.fetch!(in_flight_3.agent_connection.project_move_requests, id_3)
      assert_receive {:change_working_folder_blocked, _w3, {:project, ^canon_z}}

      timed_out_after_folder =
        in_flight_3
        |> ProjectMove.working_folder_changed(s3, id_3, {:project, canon_z})
        |> ProjectMove.receive_event(
          {:moved, id_3, canon_z, :tool, ref_3, s3, 0, {:error, :session_timeout}}
        )

      assert timed_out_after_folder.agent_connection.pending_folder_resyncs == %{}
      assert timed_out_after_folder.feedback.notifications.items == []
      assert {:ok, %{project_root: ^canon_z}} = Conversations.fetch(timed_out_after_folder, id_3)

      assert timed_out_after_folder.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_z)}."

      refute timed_out_after_folder.shell_runtime.state.notice.message =~ "timed out"
      refute timed_out_after_folder.shell_runtime.state.notice.message =~ "Scratch"

      # 4. Two chat-only timeouts (spilling Move A into retained_timeout_resyncs) followed by
      # terminal session_stopped report both Move A and Move B as terminal failure cards with zero Scratch wording.
      id_4 = "session-two-chatonly-timeouts-stop-#{System.unique_integer([:positive])}"
      s4 = spawn(fn -> blocking_session_loop(parent, {:project, canon_x}, false) end)
      on_exit(fn -> send(s4, :stop) end)

      send(s4, :arm_park_cwf_nil)

      in_flight_4a =
        make_state(dir)
        |> attach_session(id_4, s4)
        |> Conversations.update(id_4, &Conversation.in_project(&1, canon_x))
        |> ConversationWorkflow.open(id_4)
        |> ProjectMove.handle_tool_request(id_4, canon_y, s4)
        |> await_editor_move_event()

      {ref_4a, _epoch_4a} = Map.fetch!(in_flight_4a.agent_connection.project_move_requests, id_4)
      assert_receive {:change_working_folder_blocked, _w4a, {:project, ^canon_y}}

      timed_out_4a =
        in_flight_4a
        |> ProjectMove.receive_event(
          {:moved, id_4, canon_y, :tool, ref_4a, s4, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      send(s4, :recover_folder)
      send(s4, :arm_park_cwf_nil)

      in_flight_4b =
        timed_out_4a
        |> ProjectMove.handle_tool_request(id_4, canon_z, s4)
        |> await_editor_move_event()

      {ref_4b, _epoch_4b} = Map.fetch!(in_flight_4b.agent_connection.project_move_requests, id_4)
      assert_receive {:change_working_folder_blocked, _w4b, {:project, ^canon_z}}

      timed_out_4b =
        in_flight_4b
        |> ProjectMove.receive_event(
          {:moved, id_4, canon_z, :tool, ref_4b, s4, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert [{^ref_4a, ^canon_y, false}] =
               timed_out_4b.agent_connection.retained_timeout_resyncs[id_4]

      stopped_4 =
        timed_out_4b
        |> Conversations.ended(id_4, {:idle, :unavailable})
        |> ProjectMove.session_stopped(id_4)

      assert stopped_4.agent_connection.pending_folder_resyncs == %{}
      assert stopped_4.agent_connection.retained_timeout_resyncs == %{}

      cards =
        MingaEditor.RenderModel.UI.NotificationsBuilder.build(stopped_4.feedback.notifications).items

      assert [_, _] = cards

      assert Enum.any?(cards, fn c ->
               c.title =~ Project.collapse_home(canon_y) and
                 c.title =~
                   "timed out and chat folder could not be confirmed before the chat session ended."
             end)

      assert Enum.any?(cards, fn c ->
               c.title =~ Project.collapse_home(canon_z) and
                 c.title =~
                   "timed out and chat folder could not be confirmed before the chat session ended."
             end)

      Enum.each(cards, fn c -> refute c.title =~ "Scratch" end)
      refute stopped_4.shell_runtime.state.notice.message =~ "Scratch"
    end

    test "successful move to B before B's folder broadcast settles displaced Scratch check for A so moving back to A emits no old failure card",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-move-b-clears-displaced-a-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "disp-a-#{System.unique_integer([:positive])}")
      proj_b = Path.join(dir, "disp-b-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule DisplacedA do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session, :stop) end)

      # Move to A times out (leaving ref_a in early_exit_scratch_checks & pending_folder_resyncs).
      prompted_a =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_a}}} =
               prompted_a.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_a), ctx_a)
      {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

      after_to_a =
        in_flight_a
        |> ProjectMove.receive_event(
          {:moved, id, canon_a, :tool, ref_a, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Now Move to B succeeds ({:ok, B, false, true}) BEFORE any working_folder_changed(B) arrives.
      send(session, :recover_folder)

      prompted_b =
        after_to_a
        |> ProjectMove.handle_tool_request(id, canon_b, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
               prompted_b.shell_runtime.state.modal

      after_b =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_b), ctx_b)
        |> await_editor_move_event()

      assert File.exists?(Path.join(canon_b, "proto.ex"))
      assert after_b.agent_connection.early_exit_scratch_checks == %{}
      assert after_b.agent_connection.retained_early_exit_scratch_checks == %{}
      assert after_b.agent_connection.retained_timeout_resyncs == %{}
      assert after_b.agent_connection.pending_folder_resyncs == %{}
      assert after_b.feedback.notifications.items == []
      assert after_b.shell_runtime.state.notice.message =~ "Moved chat and scratch files"

      # Later moving chat to A must NOT trigger any old failure card for A!
      after_back_to_a =
        after_b
        |> ProjectMove.handle_tool_request(id, canon_a, session)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> ProjectMove.working_folder_changed(session, id, {:project, canon_a})

      assert after_back_to_a.feedback.notifications.items == []
      refute after_back_to_a.shell_runtime.state.notice.message =~ "scratch files were not moved"

      assert after_back_to_a.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_a)}."
    end

    test "same-target timeout after an earlier move already transferred files out of Scratch does not claim files remain in Scratch",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-same-target-timeout-after-xfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_a = Path.join(dir, "same-xfer-proj-a-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule SameTargetAfterXfer do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      # Move 0 (canon_a, move_files?: true) completes and transfers files out of Scratch.
      # 1) Live Move 1 timeout on the same canon_a (already_committed? == true branch at :1525).
      session_live =
        spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)

      on_exit(fn -> send(session_live, :stop) end)

      prompted_0 =
        make_state(dir)
        |> attach_session(id, session_live)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_a, session_live)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_0}}} =
               prompted_0.shell_runtime.state.modal

      after_move_0 =
        MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_0), ctx_0)
        |> await_editor_move_event()

      assert EditorState.scratch_transferred?(after_move_0, id)
      assert File.exists?(Path.join(canon_a, "proto.ex"))
      refute File.exists?(scratch_dir)

      # Seed an in-flight Move 1 targeting canon_a with move_files?: true whose timeout arrives after Move 0.
      {ref_1, _epoch_1, with_move_1} =
        after_move_0
        |> EditorState.ensure_project_move_attempt(id)

      in_flight_1 =
        EditorState.start_in_flight_project_move(
          with_move_1,
          id,
          {ref_1, session_live, make_ref()},
          {WorkingFolder.scratch(id), canon_a, true}
        )

      after_live_timeout =
        ProjectMove.receive_event(
          in_flight_1,
          {:moved, id, canon_a, :tool, ref_1, session_live, 0, {:error, :session_timeout}}
        )

      expected =
        "Move to #{Project.collapse_home(canon_a)} timed out before transferring scratch files; chat remains in #{Project.collapse_home(canon_a)}."

      assert after_live_timeout.shell_runtime.state.notice.message == expected
      refute after_live_timeout.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert after_live_timeout.feedback.notifications.items == []

      # 2) Watched post-restart Move 1 timeout on canon_a with not stale_folder? (:1804 and :4231).
      id_w = "session-same-target-watch-xfer-#{System.unique_integer([:positive])}"
      {:scratch, scratch_w} = WorkingFolder.scratch(id_w)
      File.mkdir_p!(scratch_w)
      File.write!(Path.join(scratch_w, "proto_w.ex"), "defmodule SameTargetWatchXfer do end")
      on_exit(fn -> File.rm_rf(scratch_w) end)

      old_w = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_w}, true) end)
      on_exit(fn -> send(old_w, :stop) end)
      new_w = spawn(fn -> blocking_session_loop(parent, {:project, canon_a}, false) end)
      on_exit(fn -> send(new_w, :stop) end)

      prompted_w =
        make_state(dir)
        |> attach_session(id_w, old_w)
        |> ConversationWorkflow.open(id_w)
        |> ProjectMove.handle_tool_request(id_w, canon_a, old_w)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_w}}} =
               prompted_w.shell_runtime.state.modal

      in_flight_w = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_w), ctx_w)
      {ref_w, _epoch_w} = Map.fetch!(in_flight_w.agent_connection.project_move_requests, id_w)
      assert_receive {:change_working_folder_blocked, _ww, {:project, ^canon_a}}

      restarted_w =
        in_flight_w
        |> Conversations.update(id_w, &Conversation.refresh_session_pid(&1, old_w, new_w))
        |> ProjectMove.session_restarted(id_w, old_w, new_w)

      reconcile_w =
        receive do
          {:project_move_event,
           {:session_restarted_reconciled, ^id_w, ^new_w, _, _, _, _, _} = msg} ->
            msg
        after
          1_000 -> flunk("expected reconcile message for new_w")
        end

      # Mark scratch transferred from an earlier move and commit canon_a before watched timeout/reconcile.
      # 2a) Reconcile arrives while timeout is buffered (:4231 branch).
      after_reconcile_first =
        restarted_w
        |> EditorState.mark_scratch_transferred(id_w)
        |> ProjectMove.receive_event(
          {:moved, id_w, canon_a, :tool, ref_w, old_w, 0, {:error, :session_timeout}}
        )
        |> ProjectMove.receive_event(reconcile_w)

      assert after_reconcile_first.shell_runtime.state.notice.message == expected
      refute after_reconcile_first.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert after_reconcile_first.feedback.notifications.items == []

      # 2b) Reconcile arrives first (establishing canon_a with matching ref_w seq), then timeout (:1804 branch).
      after_watch_later =
        restarted_w
        |> ProjectMove.receive_event(reconcile_w)
        |> EditorState.mark_scratch_transferred(id_w)
        |> ProjectMove.receive_event(
          {:moved, id_w, canon_a, :tool, ref_w, old_w, 0, {:error, :session_timeout}}
        )

      assert after_watch_later.shell_runtime.state.notice.message == expected
      refute after_watch_later.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert after_watch_later.feedback.notifications.items == []
    end

    test "folder broadcast while retrying a timed-out destination keeps both current and retained checks pending and retires both when retry succeeds",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-retry-keeps-retained-checks-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "retry-retained-1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule RetryRetained do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session, :stop) end)

      # Time out Move 1 to canon_1 (move_files?: true).
      prompted_1 =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      after_to_1 =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_1, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Time out Move 2 to canon_1 (move_files?: true) so Move 1 spills into retained_* and Move 2
      # sits in early_exit_scratch_checks / pending_folder_resyncs.
      send(session, :recover_folder)

      prompted_2 =
        after_to_1
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_1}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_2, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert [{^ref_1, ^canon_1, :unmoved}] =
               after_to_2.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               after_to_2.agent_connection.retained_timeout_resyncs[id]

      assert {^ref_2, ^canon_1, :unmoved} =
               after_to_2.agent_connection.early_exit_scratch_checks[id]

      # Retry Move 3 to canon_1 (move_files?: true) and emit working_folder_changed while Move 3 executes.
      send(session, :recover_folder)

      prompted_3 =
        after_to_2
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      send(session, :arm_block_cwf_success)
      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      assert_receive {:change_working_folder_blocked, _worker_3, {:project, ^canon_1}}

      during_retry =
        ProjectMove.working_folder_changed(in_flight_3, session, id, {:project, canon_1})

      # Both retained and current checks must stay pending without publishing a premature failure card!
      assert [{^ref_1, ^canon_1, :unmoved}] =
               during_retry.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               during_retry.agent_connection.retained_timeout_resyncs[id]

      assert {^ref_2, ^canon_1, :unmoved} =
               during_retry.agent_connection.early_exit_scratch_checks[id]

      refute Enum.any?(
               during_retry.feedback.notifications.items,
               &(&1.title =~ "scratch files were not moved")
             )

      # Unblock Move 3 so it completes and moves scratch files -> retires BOTH current and retained cards!
      send(session, :unblock_cwf)
      succeeded = await_editor_move_event(during_retry)

      assert succeeded.agent_connection.early_exit_scratch_checks == %{}
      assert succeeded.agent_connection.retained_early_exit_scratch_checks == %{}
      assert succeeded.agent_connection.retained_timeout_resyncs == %{}
      assert succeeded.agent_connection.pending_folder_resyncs == %{}
      assert succeeded.feedback.notifications.items == []
      assert succeeded.shell_runtime.state.notice.message =~ "Moved chat and scratch files"
    end

    test "reconciliation reply while retrying a timed-out destination defers primary and retained checks and leaves zero failure cards once retry succeeds",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-reconcile-defers-retry-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "reconcile-defer-1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule ReconcileDefer do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      old_session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(old_session, :stop) end)

      # Time out Move 1 and Move 2 to canon_1 (move_files?: true).
      prompted_1 =
        make_state(dir)
        |> attach_session(id, old_session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_1, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(old_session, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      after_to_1 =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_1, old_session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      send(old_session, :recover_folder)

      prompted_2 =
        after_to_1
        |> ProjectMove.handle_tool_request(id, canon_1, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(old_session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_1}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_2, old_session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Start Move 3 (move_files?: true) to canon_1 on old_session while pending_folder_resyncs
      # holds Move 2 and retained_* holds Move 1.
      send(old_session, :recover_folder)

      prompted_3 =
        after_to_2
        |> ProjectMove.handle_tool_request(id, canon_1, old_session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      send(old_session, :arm_block_cwf_success)
      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      assert_receive {:change_working_folder_blocked, _w3, {:project, ^canon_1}}

      # Deliver a matching :session_restarted_reconciled confirming canon_1 while Move 3 executes.
      token = make_ref()
      resyncing_3 = EditorState.put_restart_reconcile_token(in_flight_3, id, token)
      {status_gen, folder_gen} = EditorState.conversation_event_generations(resyncing_3, id)

      reconcile_msg =
        {:session_restarted_reconciled, id, old_session, {:project, canon_1}, :idle, status_gen,
         folder_gen, token}

      during_retry = ProjectMove.receive_event(resyncing_3, reconcile_msg)

      assert {:timeout_pending, ^ref_2, ^canon_1, true} =
               during_retry.agent_connection.pending_folder_resyncs[id]

      assert {^ref_2, ^canon_1, :unmoved} =
               during_retry.agent_connection.early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, :unmoved}] =
               during_retry.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               during_retry.agent_connection.retained_timeout_resyncs[id]

      refute Enum.any?(
               during_retry.feedback.notifications.items,
               &(&1.title =~ "scratch files were not moved")
             )

      # Unblock Move 3 -> completes and transfers files -> ZERO failure cards remain!
      send(old_session, :unblock_cwf)
      succeeded = await_editor_move_event(during_retry)

      assert succeeded.agent_connection.early_exit_scratch_checks == %{}
      assert succeeded.agent_connection.retained_early_exit_scratch_checks == %{}
      assert succeeded.agent_connection.retained_timeout_resyncs == %{}
      assert succeeded.agent_connection.pending_folder_resyncs == %{}
      assert succeeded.feedback.notifications.items == []
      assert File.exists?(Path.join(canon_1, "proto.ex"))
      assert succeeded.shell_runtime.state.notice.message =~ "Moved chat and scratch files"
    end

    test "second timeout after initial Scratch confirmation keeps earlier attempt pending until authoritative folder observation arrives",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-two-timeouts-after-scratch-confirm-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch_folder = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "scratch-conf-proj1-#{System.unique_integer([:positive])}")
      proj_2 = Path.join(dir, "scratch-conf-proj2-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule ScratchConfirmed do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, scratch_folder, false) end)
      on_exit(fn -> send(session, :stop) end)

      # Confirm Scratch first (so confirmed_folder_seqs is already populated with recorded: nil).
      base_state =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.working_folder_changed(session, id, scratch_folder)

      # Time out Move 1 to canon_1 (move_files?: true).
      prompted_1 =
        base_state
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      after_to_1 =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_1, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Time out Move 2 to canon_2 (move_files?: true): must NOT settle Move 1 from stale Scratch!
      send(session, :recover_folder)

      prompted_2 =
        after_to_1
        |> ProjectMove.handle_tool_request(id, canon_2, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_2}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_2, :tool, ref_2, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert [{^ref_1, ^canon_1, :unmoved}] =
               after_to_2.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               after_to_2.agent_connection.retained_timeout_resyncs[id]

      # Later authoritative confirmation of canon_1 accurately settles Move 1 as moved-without-scratch!
      confirmed_1 =
        ProjectMove.working_folder_changed(after_to_2, session, id, {:project, canon_1})

      assert confirmed_1.agent_connection.retained_early_exit_scratch_checks == %{}
      assert confirmed_1.agent_connection.retained_timeout_resyncs == %{}

      assert confirmed_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_1)}, but scratch files were not moved and remain in Scratch."
    end

    test "unmatched retained :unconfirmed check reports unconfirmed transfer and current chat location without claiming timeout or Scratch",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-unmatched-unconfirmed-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "unconfirmed-target-#{System.unique_integer([:positive])}")
      proj_2 = Path.join(dir, "unconfirmed-actual-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule UnmatchedUnconfirmed do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session, :stop) end)

      unconfirmed_ref = make_ref()

      state =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> EditorState.retain_early_exit_scratch_check(
          id,
          {unconfirmed_ref, canon_1, :unconfirmed}
        )

      settled = ProjectMove.working_folder_changed(state, session, id, {:project, canon_2})

      assert settled.agent_connection.retained_early_exit_scratch_checks == %{}

      assert settled.shell_runtime.state.notice.message ==
               "Could not confirm whether scratch files moved to #{Project.collapse_home(canon_1)}; chat remains in #{Project.collapse_home(canon_2)}."

      refute settled.shell_runtime.state.notice.message =~ "timed out"
      refute settled.shell_runtime.state.notice.message =~ "remain in Scratch"
    end

    test "folder broadcast while retrying a timed-out destination keeps pending_folder_resyncs deferred and settles both ref_1 and ref_2 if the retry fails",
         %{tmp_dir: dir} do
      parent = self()
      id = "session-retry-fails-settles-deferred-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      proj_1 = Path.join(dir, "retry-fail-1-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      File.mkdir_p!(scratch_dir)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule RetryFailDeferred do end")
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
      on_exit(fn -> send(session, :stop) end)

      # Time out Move 1 and Move 2 to canon_1 (move_files?: true).
      prompted_1 =
        make_state(dir)
        |> attach_session(id, session)
        |> ConversationWorkflow.open(id)
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_1}}} =
               prompted_1.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_1 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_1), ctx_1)
      {ref_1, _epoch_1} = Map.fetch!(in_flight_1.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w1, {:project, ^canon_1}}

      after_to_1 =
        in_flight_1
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_1, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      send(session, :recover_folder)

      prompted_2 =
        after_to_1
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_2}}} =
               prompted_2.shell_runtime.state.modal

      send(session, :arm_park_cwf_nil)
      in_flight_2 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_2), ctx_2)
      {ref_2, _epoch_2} = Map.fetch!(in_flight_2.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, _w2, {:project, ^canon_1}}

      after_to_2 =
        in_flight_2
        |> ProjectMove.receive_event(
          {:moved, id, canon_1, :tool, ref_2, session, 0, {:error, :session_timeout}}
        )
        |> await_editor_move_event()
        |> await_editor_move_event()

      # Retry Move 3 (move_files?: true) to canon_1; working_folder_changed arrives while executing.
      send(session, :recover_folder)

      prompted_3 =
        after_to_2
        |> ProjectMove.handle_tool_request(id, canon_1, session)
        |> await_editor_move_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_3}}} =
               prompted_3.shell_runtime.state.modal

      send(session, :arm_block_cwf_success)
      in_flight_3 = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted_3), ctx_3)
      {ref_3, _epoch_3} = Map.fetch!(in_flight_3.agent_connection.project_move_requests, id)
      assert_receive {:change_working_folder_blocked, worker_3, {:project, ^canon_1}}

      during_retry =
        ProjectMove.working_folder_changed(in_flight_3, session, id, {:project, canon_1})

      # pending_folder_resyncs ({:timeout_pending, ref_2, ...}) MUST stay deferred alongside retained
      # checks and ref_2's provisional card MUST NOT be retired while Move 3 is still executing.
      assert {:timeout_pending, ^ref_2, ^canon_1, true} =
               during_retry.agent_connection.pending_folder_resyncs[id]

      assert [{^ref_1, ^canon_1, :unmoved}] =
               during_retry.agent_connection.retained_early_exit_scratch_checks[id]

      assert [{^ref_1, ^canon_1, true}] =
               during_retry.agent_connection.retained_timeout_resyncs[id]

      assert {^ref_2, ^canon_1, :unmoved} =
               during_retry.agent_connection.early_exit_scratch_checks[id]

      # Now Move 3 fails (simulate worker failure / crash before scratch transfer finishes).
      Process.exit(worker_3, :kill)

      # Deliver the failure outcome directly via :committed_with_error, :error, and :session_timeout
      # paths to prove all exit paths retire ref_1 and ref_2 provisional cards cleanly.
      for outcome <- [
            {:committed_with_error, canon_1, {:file_move_failed, scratch_dir, :eacces}},
            {:error, :session_unavailable},
            {:error, :session_timeout}
          ] do
        failed =
          ProjectMove.receive_event(
            during_retry,
            {:moved, id, canon_1, :tool, ref_3, session, 0, outcome}
          )

        assert failed.agent_connection.early_exit_scratch_checks == %{}
        assert failed.agent_connection.retained_early_exit_scratch_checks == %{}
        assert failed.agent_connection.retained_timeout_resyncs == %{}
        assert failed.agent_connection.pending_folder_resyncs == %{}

        provisional_1 = "project_move:unresolved:#{id}:#{:erlang.ref_to_list(ref_1)}"
        provisional_2 = "project_move:unresolved:#{id}:#{:erlang.ref_to_list(ref_2)}"

        cards =
          MingaEditor.RenderModel.UI.NotificationsBuilder.build(failed.feedback.notifications).items

        refute Enum.any?(cards, &(&1.id in [provisional_1, provisional_2]))
        assert Enum.any?(cards, &(&1.title =~ "scratch files were not moved"))

        if outcome == {:error, :session_timeout} do
          assert [timeout_card] = cards
          assert timeout_card.repeat_count == 1
          assert timeout_card.title =~ Project.collapse_home(canon_1)
          assert timeout_card.title =~ "scratch files were not moved and remain in Scratch"
        end
      end
    end

    test "superseded move A arriving after move B and a second restart never claims chat remains in B until replacement confirms",
         %{tmp_dir: dir} do
      parent = self()

      # Cover both {:ok, ...} and {:committed_with_error, ...} for superseded move A.
      for outcome_kind <- [:ok, :committed_with_error] do
        id = "session-second-restart-stale-#{outcome_kind}-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = WorkingFolder.scratch(id)

        proj_a =
          Path.join(dir, "stale-rst-a-#{outcome_kind}-#{System.unique_integer([:positive])}")

        proj_b =
          Path.join(dir, "stale-rst-b-#{outcome_kind}-#{System.unique_integer([:positive])}")

        proj_c =
          Path.join(dir, "stale-rst-c-#{outcome_kind}-#{System.unique_integer([:positive])}")

        File.mkdir_p!(Path.join(proj_a, ".git"))
        File.mkdir_p!(Path.join(proj_b, ".git"))
        File.mkdir_p!(Path.join(proj_c, ".git"))
        {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
        {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
        {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)
        File.mkdir_p!(scratch_dir)
        File.write!(Path.join(scratch_dir, "proto.ex"), "scratch")
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        mode_1 =
          if outcome_kind == :ok, do: :block_cwf_success, else: :commit_then_collide_and_block

        pid_1 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, mode_1) end)
        on_exit(fn -> send(pid_1, :stop) end)

        prompted =
          make_state(dir)
          |> attach_session(id, pid_1)
          |> ConversationWorkflow.open(id)
          |> ProjectMove.handle_tool_request(id, canon_a, pid_1)
          |> await_editor_move_event()

        assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx}}} =
                 prompted.shell_runtime.state.modal

        in_flight_a = MoveToProjectConfirm.on_submit("y", ModalWorkflow.close(prompted), ctx)
        {ref_a, _epoch_a} = Map.fetch!(in_flight_a.agent_connection.project_move_requests, id)
        assert_receive {:change_working_folder_blocked, _wa, {:project, ^canon_a}}

        # First restart to pid_2 confirming Scratch, then Move B succeeds to canon_b (making ref_a stale).
        pid_2 = spawn(fn -> blocking_session_loop(parent, {:scratch, scratch_dir}, false) end)
        on_exit(fn -> send(pid_2, :stop) end)

        after_rst_1 =
          in_flight_a
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, pid_1, pid_2))
          |> ProjectMove.session_restarted(id, pid_1, pid_2, max_reconcile_retries: 0)
          |> await_editor_move_event()

        assert EditorState.watched_move_stale?(after_rst_1, id, ref_a) == false

        prompted_b =
          after_rst_1
          |> ProjectMove.handle_tool_request(id, canon_b, pid_2)
          |> await_editor_move_event()

        assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: ctx_b}}} =
                 prompted_b.shell_runtime.state.modal

        after_move_b =
          MoveToProjectConfirm.on_submit("n", ModalWorkflow.close(prompted_b), ctx_b)
          |> await_editor_move_event()

        assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(after_move_b, id)
        assert EditorState.watched_move_stale?(after_move_b, id, ref_a) == true

        # Second restart to pid_3 whose read fails initially (folder_unconfirmed? == true, cached canon_b).
        pid_3 = spawn(fn -> blocking_session_loop(parent, {:project, canon_c}, :nil_always) end)
        on_exit(fn -> send(pid_3, :stop) end)

        after_rst_2 =
          after_move_b
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, pid_2, pid_3))
          |> ProjectMove.session_restarted(id, pid_2, pid_3, max_reconcile_retries: 0)
          |> await_editor_move_event()

        assert EditorState.folder_unconfirmed?(after_rst_2, id)
        assert {:ok, %{project_root: ^canon_b}} = Conversations.fetch(after_rst_2, id)

        # Now Move A's old worker finishes before pid_3 confirms its folder!
        send(pid_1, :unblock_cwf)
        after_worker_a = await_editor_move_event(after_rst_2)

        refute after_worker_a.shell_runtime.state.notice.message =~ "chat remains in"

        if outcome_kind == :ok do
          assert after_worker_a.shell_runtime.state.notice.message =~
                   "chat folder is still unconfirmed"
        else
          assert [%{title: wait_title}] =
                   MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                     after_worker_a.feedback.notifications
                   ).items

          assert wait_title =~ "waiting to confirm chat folder"
          refute wait_title =~ "chat remains in"
        end

        # Replacement pid_3 finally confirms canon_c: updates cleanly to canon_c!
        resolved =
          ProjectMove.working_folder_changed(after_worker_a, pid_3, id, {:project, canon_c})

        refute EditorState.folder_unconfirmed?(resolved, id)
        assert resolved.agent_connection.pending_folder_resyncs == %{}
        assert {:ok, %{project_root: ^canon_c}} = Conversations.fetch(resolved, id)

        if outcome_kind == :ok do
          assert resolved.feedback.notifications.items == []

          assert resolved.shell_runtime.state.notice.message ==
                   "Moved scratch files to #{Project.collapse_home(canon_a)}; chat remains in #{Project.collapse_home(canon_c)}."
        else
          assert [err_card] =
                   MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                     resolved.feedback.notifications
                   ).items

          assert err_card.title =~
                   "Earlier move to #{Project.collapse_home(canon_a)} could not move scratch files"

          assert err_card.title =~ "chat remains in #{Project.collapse_home(canon_c)}"
          refute err_card.title =~ Project.collapse_home(canon_b)
        end
      end
    end
  end

  @spec blocking_session_loop(pid(), MingaAgent.WorkingFolder.t(), boolean() | atom()) :: :ok
  defp blocking_session_loop(owner, folder, mode) do
    receive do
      {:"$gen_call", from, :active?} ->
        GenServer.reply(from, mode == :approval_waiting)
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, :move_eligibility_fence} ->
        GenServer.reply(from, {:ok, {folder, 0}})
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, :working_folder_snapshot} ->
        GenServer.reply(from, {blocking_snapshot_folder(folder, mode), 0})
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, {:working_folder_snapshot, _commit_token}} ->
        GenServer.reply(from, {blocking_snapshot_folder(folder, mode), 0, :not_committed})
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, {:refresh_working_folder_prefix, _expected_folder}} ->
        GenServer.reply(from, :ok)
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, :working_folder} when mode == :block_reconcile_read ->
        {caller_pid, _tag} = from
        mon = Process.monitor(caller_pid)
        send(owner, {:working_folder_blocked, caller_pid})

        receive do
          :unblock_reconcile ->
            Process.demonitor(mon, [:flush])
            GenServer.reply(from, folder)
            blocking_session_loop(owner, folder, false)

          {:DOWN, ^mon, :process, ^caller_pid, _reason} ->
            blocking_session_loop(owner, folder, false)
        end

      {:"$gen_call", from, :working_folder} when mode == :nil_once ->
        GenServer.reply(from, nil)
        blocking_session_loop(owner, folder, false)

      {:"$gen_call", from, :working_folder} when mode == :nil_always ->
        GenServer.reply(from, nil)
        blocking_session_loop(owner, folder, :nil_always)

      {:"$gen_call", from, :working_folder} when mode == :unavailable_always ->
        GenServer.reply(from, {:unavailable, :none})
        blocking_session_loop(owner, folder, :unavailable_always)

      :recover_folder ->
        blocking_session_loop(owner, folder, false)

      :recover_folder_once ->
        blocking_session_loop(owner, folder, :nil_once)

      {:"$gen_call", from, :working_folder} ->
        GenServer.reply(from, folder)
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, :status} ->
        status = if mode == :approval_waiting, do: :thinking, else: :idle
        GenServer.reply(from, status)
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, :editor_snapshot} when mode == :status_nil_once ->
        GenServer.reply(from, %{display_status: nil})
        blocking_session_loop(owner, folder, false)

      {:"$gen_call", from, :editor_snapshot} when mode == :status_nil_always ->
        GenServer.reply(from, %{display_status: nil})
        blocking_session_loop(owner, folder, :status_nil_always)

      {:"$gen_call", from, :editor_snapshot} ->
        display = if mode == :approval_waiting, do: :approval_waiting, else: :idle
        GenServer.reply(from, %{display_status: display})
        blocking_session_loop(owner, folder, mode)

      {:"$gen_call", from, cwf_msg}
      when is_tuple(cwf_msg) and elem(cwf_msg, 0) == :change_working_folder ->
        handle_blocking_cwf_call(owner, folder, mode, from, cwf_msg)

      :arm_park_cwf_nil ->
        blocking_session_loop(owner, folder, :park_cwf_nil)

      :arm_block_cwf_success ->
        blocking_session_loop(owner, folder, :block_cwf_success)

      :rearm_block ->
        blocking_session_loop(owner, folder, true)

      :rearm_reconcile_block ->
        blocking_session_loop(owner, folder, :block_reconcile)

      :stop ->
        :ok
    end
  end

  defp blocking_snapshot_folder(_folder, :nil_always), do: nil
  defp blocking_snapshot_folder(_folder, :unavailable_always), do: {:unavailable, :none}
  defp blocking_snapshot_folder(folder, _mode), do: folder

  defp handle_blocking_cwf_call(owner, folder, mode, from, cwf_msg) do
    {new_folder, before_commit, receipt?} = normalize_blocking_cwf(cwf_msg)
    success_reply = if receipt?, do: {:ok, {:committed, 1}}, else: :ok
    dispatch_blocking_cwf(mode, owner, folder, from, new_folder, before_commit, success_reply)
  end

  defp dispatch_blocking_cwf(mode, owner, folder, {caller_pid, _tag}, new_folder, _before, _reply)
       when mode in [true, :commit_before_block, :block_reconcile] do
    mon = Process.monitor(caller_pid)
    next_folder = if mode == :commit_before_block, do: new_folder, else: folder
    next_mode = if mode == :block_reconcile, do: :block_reconcile_read, else: false
    send(owner, {:change_working_folder_blocked, caller_pid, new_folder})

    receive do
      {:DOWN, ^mon, :process, ^caller_pid, _reason} ->
        blocking_session_loop(owner, next_folder, next_mode)
    end
  end

  defp dispatch_blocking_cwf(
         :collide_on_commit,
         owner,
         _folder,
         from,
         new_folder,
         before_commit,
         success_reply
       ) do
    run_before_commit(before_commit)
    {:project, dir} = new_folder
    File.write!(Path.join(dir, "proto.ex"), "existing target file")
    GenServer.reply(from, success_reply)
    blocking_session_loop(owner, new_folder, false)
  end

  defp dispatch_blocking_cwf(
         :block_cwf_success,
         owner,
         _folder,
         {caller_pid, _tag} = from,
         new_folder,
         before_commit,
         success_reply
       ) do
    send(owner, {:change_working_folder_blocked, caller_pid, new_folder})

    receive do
      :unblock_cwf ->
        run_before_commit(before_commit)
        GenServer.reply(from, success_reply)
        blocking_session_loop(owner, new_folder, false)

      :stop ->
        :ok
    end
  end

  defp dispatch_blocking_cwf(
         :commit_then_collide_and_block,
         owner,
         _folder,
         from,
         new_folder,
         before_commit,
         success_reply
       ) do
    run_before_commit(before_commit)
    {:project, dir} = new_folder
    File.write!(Path.join(dir, "proto.ex"), "existing target file")
    send(owner, {:change_working_folder_blocked, self(), new_folder})

    receive do
      :unblock_cwf ->
        GenServer.reply(from, success_reply)
        blocking_session_loop(owner, new_folder, false)

      :stop ->
        :ok
    end
  end

  defp dispatch_blocking_cwf(
         :park_cwf_nil,
         owner,
         folder,
         {caller_pid, _tag},
         new_folder,
         _before,
         _reply
       ) do
    send(owner, {:change_working_folder_blocked, caller_pid, new_folder})
    blocking_session_loop(owner, folder, :nil_always)
  end

  defp dispatch_blocking_cwf(
         _mode,
         owner,
         _folder,
         from,
         new_folder,
         before_commit,
         success_reply
       ) do
    run_before_commit(before_commit)
    GenServer.reply(from, success_reply)
    blocking_session_loop(owner, new_folder, false)
  end

  defp run_before_commit(fun) when is_function(fun, 0), do: _ = fun.()
  defp run_before_commit(_), do: :ok

  defp normalize_blocking_cwf({:change_working_folder, new_folder}),
    do: {new_folder, nil, false}

  defp normalize_blocking_cwf({:change_working_folder, new_folder, _fence}),
    do: {new_folder, nil, false}

  defp normalize_blocking_cwf({:change_working_folder, new_folder, _fence, _deadline}),
    do: {new_folder, nil, false}

  defp normalize_blocking_cwf(
         {:change_working_folder, new_folder, _fence, _deadline, before_commit}
       ),
       do: {new_folder, before_commit, false}

  defp normalize_blocking_cwf(
         {:change_working_folder, new_folder, _fence, _deadline, before_commit, _receipt}
       ),
       do: {new_folder, before_commit, true}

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

      refute ProjectMove.unreviewed_edits?(state, session_id)
      refused = state |> ProjectMove.open() |> await_event()

      assert refused.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in proj before moving this chat."
    end

    test "allows idle chat in Plan Mode to open SPC m p and move to a project", %{tmp_dir: dir} do
      session_id = "session-plan-idle-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert :ok = Session.enter_plan(session)
      assert Session.status(session) == :plan
      refute Session.active?(session)

      state =
        attach_session(make_state(dir), session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :plan))

      prompted = state |> ProjectMove.open() |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               prompted.shell_runtime.state.modal

      target = Path.join(dir, "plan-idle-dest")

      moved =
        prompted
        |> ProjectMove.submit_target(target)
        |> await_event()
        |> await_event()

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert Session.working_folder(session) == {:project, canon_target}
      assert Session.status(session) == :plan
      assert moved.shell_runtime.state.notice.message =~ "Created project"
    end

    test "refuses move during an active turn in Plan Mode with the stop-turn message", %{
      tmp_dir: dir
    } do
      session_id = "session-plan-active-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      assert :ok = Session.subscribe(session)
      assert :ok = Session.enter_plan(session)
      assert_receive {:agent_event, ^session, {:stop_target_changed, nil}}
      assert :ok = Session.send_prompt(session, "Plan the feature")
      assert_receive {:agent_event, ^session, {:stop_target_changed, {^session_id, _req_id}}}
      assert_receive {:agent_event, ^session, {:text_delta, _}}
      assert Session.status(session) == :plan
      assert Session.active?(session)

      # Even when Conversation.status is :plan and Tasks has not observed stop_target yet,
      # the worker checks Session.active?(session) and refuses with the exact stop-turn message.
      state =
        attach_session(make_state(dir), session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :plan))

      refused_open = state |> ProjectMove.open() |> await_event()

      assert refused_open.shell_runtime.state.notice.message ==
               "Stop the current turn before moving this chat."

      target = Path.join(dir, "plan-active-dest")
      refused_submit = state |> ProjectMove.submit_target(target) |> await_event()

      assert refused_submit.shell_runtime.state.notice.message ==
               "Stop the current turn before moving this chat."

      assert Session.working_folder(session) == scratch

      # When Tasks tracks stop_target, open/1 refuses synchronously too.
      tracked =
        state
        |> TaskWorkflow.follow(session, session_id: session_id)
        |> TaskWorkflow.observe(session, {:stop_target_changed, {session_id, "req-1"}})

      refused_sync = ProjectMove.open(tracked)

      assert refused_sync.shell_runtime.state.notice.message ==
               "Stop the current turn before moving this chat."

      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:stop_target_changed, nil}}
      refute Session.active?(session)

      # Once the Plan Mode turn finishes, SPC m p succeeds.
      untracked = TaskWorkflow.observe(tracked, session, {:stop_target_changed, nil})
      prompted = untracked |> ProjectMove.open() |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               prompted.shell_runtime.state.modal

      prompted
      |> ProjectMove.submit_target(target)
      |> await_event()
      |> await_event()

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert Session.working_folder(session) == {:project, canon_target}
    end

    test "blocks both command and tool workflows when closed files in the source project have saved pending edits for this session",
         %{tmp_dir: dir} do
      session_id = "session-closed-dirty-#{System.unique_integer([:positive])}"
      other_session_id = "session-other-#{System.unique_integer([:positive])}"
      clean_session_id = "session-clean-#{System.unique_integer([:positive])}"

      source_proj = Path.join(dir, "source-proj")
      unrelated_proj = Path.join(dir, "unrelated-proj")
      target_proj = Path.join(dir, "dest-proj")
      swap_dir = Path.join(dir, "swap")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(unrelated_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))

      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_unrelated} = Minga.Project.Root.canonical_path(unrelated_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      events = :"project_move_review_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})

      closed_path = Path.join(canon_source, "closed.ex")
      other_task_path = Path.join(canon_source, "other.ex")
      save_closed_minga_edit(closed_path, session_id, swap_dir, events)
      save_closed_minga_edit(other_task_path, other_session_id, swap_dir, events)

      {:ok, index} =
        ReviewIndex.ensure_started(canon_source,
          events_registry: events,
          swap_opts: [swap_dir: swap_dir]
        )

      _ = Call.state(index)

      on_exit(fn ->
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
      end)

      assert Enum.sort(ReviewIndex.files(canon_source)) ==
               Enum.sort([closed_path, other_task_path])

      assert Buffer.pid_for_file(closed_path) == :not_found
      assert Buffer.pid_for_file(other_task_path) == :not_found

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      state = make_state(dir)

      # Point the file tree at an unrelated project to prove the refusal names the source project.
      file_tree =
        MingaEditor.State.FileTree.set_project_root(state.workspace.file_tree, canon_unrelated)

      state =
        %{
          state
          | session: EditorSessionState.new(swap_dir: swap_dir),
            extension_surfaces: %{state.extension_surfaces | events_registry: events},
            workspace: SessionState.set_file_tree(state.workspace, file_tree)
        }
        |> attach_session(session_id, session)

      expected = "Keep or reject pending changes in source-proj before moving this chat."
      :ok = Events.subscribe(:buffer_closed, events)

      # 1. SPC m p command open check blocks and names source-proj.
      refused_open = state |> ProjectMove.open() |> await_event()
      assert refused_open.shell_runtime.state.notice.message == expected
      assert Session.working_folder(session) == {:project, canon_source}
      assert_receive {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^closed_path}}

      assert_receive {:minga_event, :buffer_closed,
                      %Events.BufferClosedEvent{path: ^other_task_path}}

      assert Buffer.pid_for_file(closed_path) == :not_found

      # 2. Target submission blocks and names source-proj.
      refused_submit = state |> ProjectMove.submit_target(canon_target) |> await_event()
      assert refused_submit.shell_runtime.state.notice.message == expected
      assert Session.working_folder(session) == {:project, canon_source}
      assert_receive {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^closed_path}}

      assert_receive {:minga_event, :buffer_closed,
                      %Events.BufferClosedEvent{path: ^other_task_path}}

      # 3. Idle tool request path blocks and names source-proj.
      refused_tool_idle =
        state
        |> ProjectMove.handle_tool_request(session_id, canon_target, false)
        |> await_event()

      assert refused_tool_idle.shell_runtime.state.notice.message == expected
      assert Session.working_folder(session) == {:project, canon_source}
      assert_receive {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^closed_path}}

      assert_receive {:minga_event, :buffer_closed,
                      %Events.BufferClosedEvent{path: ^other_task_path}}

      # 4. Queued tool request drained on idle blocks and names source-proj.
      refused_tool_queued =
        state
        |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))
        |> ProjectMove.handle_tool_request(session_id, canon_target, false)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)
        |> await_event()

      assert refused_tool_queued.shell_runtime.state.notice.message == expected
      assert Session.working_folder(session) == {:project, canon_source}
      assert_receive {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^closed_path}}

      assert_receive {:minga_event, :buffer_closed,
                      %Events.BufferClosedEvent{path: ^other_task_path}}

      assert Buffer.pid_for_file(closed_path) == :not_found
      assert Buffer.pid_for_file(other_task_path) == :not_found

      # 5. Another session in the same source project with no pending edits of its own can move.
      clean_session =
        start_session(
          session_id: clean_session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      clean_state = attach_session(state, clean_session_id, clean_session)
      clean_prompted = clean_state |> ProjectMove.open() |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
               clean_prompted.shell_runtime.state.modal

      clean_prompted
      |> ProjectMove.submit_target(canon_target)
      |> await_event()
      |> await_event()

      assert Session.working_folder(clean_session) == {:project, canon_target}
    end

    test "blocks idle move_to_project tool request when session has pending edits in an open buffer",
         %{tmp_dir: dir} do
      session_id = "session-tool-open-dirty-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "tool-source-proj")
      target_proj = Path.join(dir, "tool-dest-proj")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      file = Path.join(canon_source, "open.ex")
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
          EditSource.minga(session_id, "call-1")
        )

      state = attach_session(make_state(dir), session_id, session)
      buffers = %Buffers{active: buf, list: [buf], active_index: 0}
      state = %{state | workspace: SessionState.activate_buffer(state.workspace, buffers)}

      refused =
        state
        |> ProjectMove.handle_tool_request(session_id, canon_target, false)
        |> await_event()

      assert refused.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in tool-source-proj before moving this chat."

      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "refuses a prepared scratch-confirm move when an edit becomes pending before confirmation commits",
         %{tmp_dir: dir} do
      session_id = "session-race-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end\n")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state = attach_session(make_state(dir), session_id, session)
      target = Path.join(dir, "race-scratch-dest")

      prompted = state |> ProjectMove.submit_target(target) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context}}} =
               prompted.shell_runtime.state.modal

      # An edit becomes pending after prepare_move returned {:prompt_scratch_confirm, ...}.
      buf = start_supervised!({BufferProcess, file_path: proto})

      :ok =
        BufferProcess.apply_edit(
          buf,
          0,
          0,
          0,
          0,
          "# pending\n",
          EditSource.minga(session_id, "late-call")
        )

      buffers = %Buffers{active: buf, list: [buf], active_index: 0}

      dirty_state = %{
        prompted
        | workspace: SessionState.activate_buffer(prompted.workspace, buffers)
      }

      refused = "y" |> MoveToProjectConfirm.on_submit(dirty_state, context) |> await_event()

      assert refused.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in scratch folder before moving this chat."

      assert Session.working_folder(session) == scratch
      assert File.exists?(proto)
      refute File.exists?(target)
    end

    test "refuses a prepared ready move when an edit becomes pending in an open or closed file before commit",
         %{tmp_dir: dir} do
      session_id = "session-race-ready-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "race-source")
      target_proj = Path.join(dir, "race-target")
      swap_dir = Path.join(dir, "race-swap")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      events = :"project_move_race_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})

      {:ok, index} =
        ReviewIndex.ensure_started(canon_source,
          events_registry: events,
          swap_opts: [swap_dir: swap_dir]
        )

      _ = Call.state(index)

      on_exit(fn ->
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
      end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      base = make_state(dir)

      state =
        %{
          base
          | session: EditorSessionState.new(swap_dir: swap_dir),
            extension_surfaces: %{base.extension_surfaces | events_registry: events}
        }
        |> attach_session(session_id, session)

      # Case 1: prepared {:ready, ...} event arrives after a closed-file edit lands in ReviewIndex.
      state_preparing = ProjectMove.submit_target(state, canon_target)

      assert_receive {:project_move_event,
                      {:prepared, _, ^session_id, ^canon_target, :prompt, {:ready, _, _}} =
                        prepared_ready_event}

      closed_path = Path.join(canon_source, "late_closed.ex")
      save_closed_minga_edit(closed_path, session_id, swap_dir, events)
      _ = Call.state(index)
      assert closed_path in ReviewIndex.files(canon_source)

      refused_before_execute =
        state_preparing
        |> ProjectMove.receive_event(prepared_ready_event)
        |> await_event()

      assert refused_before_execute.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in race-source before moving this chat."

      assert Session.working_folder(session) == {:project, canon_source}

      # Case 2: edit becomes pending after start_execute was dispatched, right before execute_move_io commits.
      open_path = Path.join(canon_source, "late_open.ex")
      File.write!(open_path, "original\n")
      buf = start_supervised!({BufferProcess, file_path: open_path}, id: :late_open_buf)

      :ok =
        BufferProcess.apply_edit(
          buf,
          0,
          0,
          0,
          0,
          "pending ",
          EditSource.minga(session_id, "late-commit-call")
        )

      review_context = %{
        displayed_pending?: false,
        buffers: [buf],
        events_registry: events,
        acquire_opts: [swap_dir: swap_dir]
      }

      uncreated_target = Path.join(dir, "never-created-dest")

      assert {:error, {:unreviewed_edits, "race-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, uncreated_target},
                 false,
                 session_id: session_id,
                 review_context: review_context
               )

      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(uncreated_target)
    end

    test "blocks closed saved pending edits in scratch, plain folder without ReviewIndex, and symlinked project root",
         %{tmp_dir: dir} do
      swap_dir = Path.join(dir, "no-index-swap")
      events = :"project_move_no_index_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})
      dest = Path.join(dir, "clean-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, canon_dest} = Minga.Project.Root.canonical_path(dest)

      base = make_state(dir)

      base = %{
        base
        | session: EditorSessionState.new(swap_dir: swap_dir),
          extension_surfaces: %{base.extension_surfaces | events_registry: events}
      }

      # (a) Scratch folder with closed saved pending edit and no ReviewIndex.
      scratch_id = "session-scratch-closed-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(scratch_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "draft.ex")
      save_closed_minga_edit(scratch_file, scratch_id, swap_dir, events)

      scratch_session =
        start_session(
          session_id: scratch_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      scratch_state = attach_session(base, scratch_id, scratch_session)

      refused_scratch_open = scratch_state |> ProjectMove.open() |> await_event()

      assert refused_scratch_open.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in scratch folder before moving this chat."

      refused_scratch_tool =
        scratch_state
        |> ProjectMove.handle_tool_request(scratch_id, canon_dest, false)
        |> await_event()

      assert refused_scratch_tool.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in scratch folder before moving this chat."

      assert Session.working_folder(scratch_session) == scratch

      # (b) Plain folder (not a git project, no ReviewIndex started) with closed saved pending edit.
      plain_id = "session-plain-closed-#{System.unique_integer([:positive])}"
      plain_dir = Path.join(dir, "plain-notes")
      File.mkdir_p!(plain_dir)
      {:ok, canon_plain} = Minga.Project.Root.canonical_path(plain_dir)
      plain_file = Path.join(canon_plain, "note.md")
      save_closed_minga_edit(plain_file, plain_id, swap_dir, events)

      plain_session =
        start_session(
          session_id: plain_id,
          provider_opts: [working_folder: {:folder, canon_plain}, project_root: canon_plain]
        )

      plain_state = attach_session(base, plain_id, plain_session)

      refused_plain = plain_state |> ProjectMove.open() |> await_event()

      assert refused_plain.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in plain-notes before moving this chat."

      refused_plain_tool =
        plain_state
        |> ProjectMove.handle_tool_request(plain_id, canon_dest, false)
        |> await_event()

      assert refused_plain_tool.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in plain-notes before moving this chat."

      assert Session.working_folder(plain_session) == {:folder, canon_plain}

      # (c) Symlinked project root with closed saved pending edit under the real path and no ReviewIndex.
      sym_id = "session-symlink-closed-#{System.unique_integer([:positive])}"
      real_proj = Path.join(dir, "real-proj")
      sym_proj = Path.join(dir, "sym-proj")
      File.mkdir_p!(Path.join(real_proj, ".git"))
      File.ln_s!(real_proj, sym_proj)
      {:ok, canon_real} = Minga.Project.Root.canonical_path(real_proj)

      sym_file = Path.join(canon_real, "lib.ex")
      save_closed_minga_edit(sym_file, sym_id, swap_dir, events)

      sym_session =
        start_session(
          session_id: sym_id,
          provider_opts: [working_folder: {:project, sym_proj}, project_root: sym_proj]
        )

      sym_state = attach_session(base, sym_id, sym_session)

      refused_sym = sym_state |> ProjectMove.open() |> await_event()

      assert refused_sym.shell_runtime.state.notice.message ==
               "Keep or reject pending changes in sym-proj before moving this chat."

      assert Session.working_folder(sym_session) == {:project, sym_proj}
    end

    test "fails closed when an open buffer fails inspection with a non-noproc exit and ignores cleanly-gone noproc buffers",
         %{tmp_dir: dir} do
      session_id = "session-unavailable-buf-#{System.unique_integer([:positive])}"
      proj = Path.join(dir, "unavail-proj")
      dest = Path.join(dir, "unavail-dest")
      File.mkdir_p!(Path.join(proj, ".git"))
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, canon_proj} = Minga.Project.Root.canonical_path(proj)
      {:ok, canon_dest} = Minga.Project.Root.canonical_path(dest)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_proj}, project_root: canon_proj]
        )

      # Non-noproc exit during BufferProcess.prepare_task_reject/3 must fail closed.
      crashing_buf =
        spawn(fn ->
          receive do
            {:"$gen_call", _from, _req} -> exit(:boom)
          end
        end)

      refused =
        ProjectMove.check_open_eligibility(session_id, session, %{
          displayed_pending?: false,
          buffers: [crashing_buf],
          events_registry: Minga.Events.default_registry(),
          acquire_opts: [swap_dir: nil]
        })

      assert refused == {:error, {:unreviewed_edits, "unavail-proj"}}

      # A cleanly exited (:noproc) buffer does not block when no persisted review exists.
      {gone_buf, mon} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^mon, :process, ^gone_buf, :normal}

      assert {:ok, {:project, ^canon_proj}} =
               ProjectMove.check_open_eligibility(session_id, session, %{
                 displayed_pending?: false,
                 buffers: [gone_buf],
                 events_registry: Minga.Events.default_registry(),
                 acquire_opts: [swap_dir: nil]
               })

      # Confirm move still succeeds when cleanly gone buffer is ignored.
      assert {:ok, ^canon_dest, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_proj},
                 {:existing, canon_dest},
                 false
               )
    end

    test "ignores pending edits in open buffers outside source root (including sibling prefix dirs) while blocking edits inside source root and symlinked roots",
         %{tmp_dir: dir} do
      session_id = "session-open-scope-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "proj")
      sibling_prefix = Path.join(dir, "proj-other")
      elsewhere = Path.join(dir, "elsewhere")
      target = Path.join(dir, "dest")
      source_link = Path.join(dir, "proj-link")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(sibling_prefix, ".git"))
      File.mkdir_p!(elsewhere)
      File.mkdir_p!(Path.join(target, ".git"))
      File.ln_s!(source, source_link)

      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      {:ok, canon_sibling} = Minga.Project.Root.canonical_path(sibling_prefix)
      {:ok, canon_elsewhere} = Minga.Project.Root.canonical_path(elsewhere)

      sibling_file = Path.join(canon_sibling, "note.ex")
      elsewhere_file = Path.join(canon_elsewhere, "other.ex")
      inside_file = Path.join(canon_source, "app.ex")
      inside_via_link = Path.join(source_link, "app.ex")
      File.write!(sibling_file, "defmodule Note do end\n")
      File.write!(elsewhere_file, "defmodule Other do end\n")
      File.write!(inside_file, "defmodule App do end\n")

      sibling_buf = start_supervised!({BufferProcess, file_path: sibling_file}, id: :sibling_buf)

      elsewhere_buf =
        start_supervised!({BufferProcess, file_path: elsewhere_file}, id: :elsewhere_buf)

      for buf <- [sibling_buf, elsewhere_buf] do
        :ok =
          BufferProcess.apply_edit(
            buf,
            0,
            0,
            0,
            0,
            "# outside pending\n",
            EditSource.minga(session_id, "outside-step")
          )
      end

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      outside_context = %{
        displayed_pending?: true,
        displayed_pending_paths: [sibling_file, elsewhere_file],
        buffers: [sibling_buf, elsewhere_buf],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Open buffers and displayed review outside source (even sharing "proj" string prefix) must not block.
      assert {:ok, {:project, ^canon_source}} =
               ProjectMove.check_open_eligibility(session_id, session, outside_context)

      # A clean open buffer inside source (even via symlink) and outside pending edits must not block moving.
      inside_buf = start_supervised!({BufferProcess, file_path: inside_via_link}, id: :inside_buf)

      assert {:ok, ^canon_target, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 review_context: %{
                   outside_context
                   | buffers: [sibling_buf, elsewhere_buf, inside_buf]
                 }
               )

      assert Session.working_folder(session) == {:project, canon_target}

      # Once source has a pending edit (via symlinked path), moving out of source_link is blocked.
      session_2 =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, source_link}, project_root: source_link]
        )

      :ok =
        BufferProcess.apply_edit(
          inside_buf,
          0,
          0,
          0,
          0,
          "# inside pending\n",
          EditSource.minga(session_id, "inside-step")
        )

      blocked_context = %{
        displayed_pending?: false,
        displayed_pending_paths: [],
        buffers: [sibling_buf, elsewhere_buf, inside_buf],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      assert {:error, {:unreviewed_edits, "proj-link"}} =
               ProjectMove.check_open_eligibility(session_id, session_2, blocked_context)

      assert {:error, {:unreviewed_edits, "proj-link"}} =
               ProjectMove.execute_move_io(
                 session_2,
                 {:project, source_link},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 review_context: blocked_context
               )

      assert Session.working_folder(session_2) == {:project, source_link}
    end

    test "ignores stale open_checked and prepared events on switched chat, replaced session pid, or open modal",
         %{tmp_dir: dir} do
      id_a = "session-stale-a-#{System.unique_integer([:positive])}"
      id_b = "session-stale-b-#{System.unique_integer([:positive])}"
      {:scratch, dir_a} = scratch_a = WorkingFolder.scratch(id_a)
      {:scratch, dir_b} = scratch_b = WorkingFolder.scratch(id_b)
      File.write!(Path.join(dir_a, "proto.ex"), "defmodule Proto do end\n")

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

      dest = Path.join(dir, "stale-dest")
      File.mkdir_p!(Path.join(dest, ".git"))
      {:ok, canon_dest} = Minga.Project.Root.canonical_path(dest)

      # 1. Switched chat: stale :open_checked and :prepared for id_a while id_b is focused.
      switched_state =
        make_state(dir)
        |> attach_session(id_a, session_a)
        |> attach_session(id_b, session_b)

      stale_attempt_a = %{ref: make_ref(), session: session_a, idle_gen: 0}

      assert switched_state ==
               ProjectMove.receive_event(
                 switched_state,
                 {:open_checked, id_a, session_a, {:ok, scratch_a}}
               )

      assert switched_state ==
               ProjectMove.receive_event(
                 switched_state,
                 {:prepared, stale_attempt_a, id_a, canon_dest, :prompt,
                  {:ready, scratch_a, {:existing, canon_dest}}}
               )

      assert Session.working_folder(session_a) == scratch_a

      # Real active :prompt attempt on session_a followed by switching to session_b must clear
      # @active_attempt_key when the stale :prepared arrives, so switching back leaves session_a unblocked.
      started_on_a =
        make_state(dir)
        |> attach_session(id_a, session_a)
        |> ProjectMove.submit_target(canon_dest)

      assert ProjectMove.moving_session?(started_on_a, session_a)

      assert_receive {:project_move_event,
                      {:prepared, _active_attempt, ^id_a, ^canon_dest, :prompt, _result} =
                        active_prepared_event}

      switched_while_preparing = attach_session(started_on_a, id_b, session_b)

      after_stale_prepared =
        ProjectMove.receive_event(switched_while_preparing, active_prepared_event)

      refute ProjectMove.moving_session?(after_stale_prepared, session_a)
      switched_back = attach_session(after_stale_prepared, id_a, session_a)
      refute ProjectMove.moving_session?(switched_back, session_a)
      assert Session.working_folder(session_a) == scratch_a

      # 2. Replaced session pid: stale :open_checked and :prepared (:tool and :prompt) with old pid.
      replacement =
        start_session(
          session_id: id_a,
          provider_opts: [working_folder: scratch_a, project_root: dir_a]
        )

      replaced_state =
        make_state(dir)
        |> attach_session(id_a, replacement)

      assert replaced_state ==
               ProjectMove.receive_event(
                 replaced_state,
                 {:open_checked, id_a, session_a, {:ok, scratch_a}}
               )

      assert replaced_state ==
               ProjectMove.receive_event(
                 replaced_state,
                 {:prepared, stale_attempt_a, id_a, canon_dest, :tool,
                  {:ready, scratch_a, {:existing, canon_dest}}}
               )

      assert Session.working_folder(session_a) == scratch_a
      assert Session.working_folder(replacement) == scratch_a

      # 3. Open modal: do not open MovePrompt or MoveToProjectConfirm over an active modal.
      preparing_modal_state =
        make_state(dir)
        |> attach_session(id_a, session_a)
        |> ProjectMove.handle_tool_request(id_a, canon_dest, false)

      assert_receive {:project_move_event,
                      {:prepared, _, ^id_a, ^canon_dest, :tool, {:prompt_scratch_confirm, _}} =
                        confirm_event}

      with_modal = ProjectCommands.execute(preparing_modal_state, :project_new)

      assert {:new_project, _} = with_modal.shell_runtime.state.modal

      after_open_checked =
        ProjectMove.receive_event(with_modal, {:open_checked, id_a, session_a, {:ok, scratch_a}})

      assert {:new_project, _} = after_open_checked.shell_runtime.state.modal

      after_confirm = ProjectMove.receive_event(with_modal, confirm_event)

      assert {:new_project, _} = after_confirm.shell_runtime.state.modal
    end

    test "ignores late {:moved, ...} result from an older attempt after a newer move completes",
         %{tmp_dir: dir} do
      session_id = "session-late-moved-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end\n")

      proj_a = Path.join(dir, "late-proj-a")
      proj_b = Path.join(dir, "late-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state_0 = attach_session(make_state(dir), session_id, session)

      # Move 1: prepare scratch -> proj_a and capture its {:moved, attempt_1, ...} without delivering yet.
      state_1 = state_0 |> ProjectMove.submit_target(canon_a) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context_1}}} =
               state_1.shell_runtime.state.modal

      moving_1_state = MoveToProjectConfirm.on_submit("y", state_1, context_1)

      assert_receive {:project_move_event,
                      {:moved, _attempt_1, ^session_id, ^canon_a, :prompt,
                       {:ok, ^canon_a, false, true}} = late_moved_1}

      assert Session.working_folder(session) == {:project, canon_a}

      # Move 2 starts on the same session and wins (proj_a -> proj_b).
      after_move_2 =
        moving_1_state
        |> ProjectMove.handle_tool_request(session_id, canon_b, false)
        |> await_move_ok(session_id)

      assert after_move_2.workspace.file_tree.project_root == canon_b

      assert after_move_2.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_b)}."

      # Deliver Move 1's late {:moved, ...}: Project B stays active and Move 1 does not announce itself.
      after_late_1 = ProjectMove.receive_event(after_move_2, late_moved_1)

      assert after_late_1.workspace.file_tree.project_root == canon_b

      assert after_late_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_b)}."

      assert Session.working_folder(session) == {:project, canon_b}
      refute ProjectMove.moving_session?(after_late_1, session)
    end

    test "still activates and announces Move 1 when Move 2 starts after Move 1 commits and Move 2 fails",
         %{tmp_dir: dir} do
      session_id = "session-late-moved-fail2-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      File.write!(Path.join(scratch_dir, "proto.ex"), "defmodule Proto do end\n")

      proj_a = Path.join(dir, "late-fail2-proj-a")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      blocked_target = "/"

      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      state_0 = attach_session(make_state(dir), session_id, session)

      # Move 1 commits Session to proj_a and produces late_moved_1 before Move 2 fails.
      state_1 = state_0 |> ProjectMove.submit_target(canon_a) |> await_event()

      assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm, context: context_1}}} =
               state_1.shell_runtime.state.modal

      moving_1_state = MoveToProjectConfirm.on_submit("y", state_1, context_1)

      assert_receive {:project_move_event,
                      {:moved, _attempt_1, ^session_id, ^canon_a, :prompt,
                       {:ok, ^canon_a, false, true}} = late_moved_1}

      assert Session.working_folder(session) == {:project, canon_a}

      # Move 2 starts (overwriting @active_attempt_key) and fails without committing.
      after_move_2_failed =
        moving_1_state
        |> ProjectMove.handle_tool_request(session_id, blocked_target, false)
        |> await_event()

      assert after_move_2_failed.workspace.file_tree.project_root != canon_a

      # Move 1's committed {:moved, ...} still activates proj_a and announces it.
      after_late_1 = ProjectMove.receive_event(after_move_2_failed, late_moved_1)

      assert after_late_1.workspace.file_tree.project_root == canon_a

      assert after_late_1.shell_runtime.state.notice.message ==
               "Moved chat and scratch files to #{Project.collapse_home(canon_a)}."

      assert Session.working_folder(session) == {:project, canon_a}
    end

    test "activates Y and announces Move 1 when Move 1 (X -> Y) is held staging while Move 2 (stay in X) returns, then Move 1 commits Y",
         %{tmp_dir: dir} do
      session_id = "session-overlap-noop-#{System.unique_integer([:positive])}"
      proj_x = Path.join(dir, "overlap-proj-x")
      proj_y = Path.join(dir, "overlap-proj-y")
      File.mkdir_p!(Path.join(proj_x, ".git"))
      File.mkdir_p!(Path.join(proj_y, ".git"))
      {:ok, canon_x} = Minga.Project.Root.canonical_path(proj_x)
      {:ok, canon_y} = Minga.Project.Root.canonical_path(proj_y)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_x}, project_root: canon_x]
        )

      test_pid = self()
      hold_scan = :atomics.new(1, [])
      shim_path = Path.join(canon_x, "overlap_held.ex")

      held_buf =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(Minga.Buffer.Registry, shim_path, nil)
             send(test_pid, {:overlap_shim_ready, self()})
             overlap_held_buf_loop(hold_scan, test_pid, nil)
           end},
          id: {:overlap_held_buf, System.unique_integer([:positive])}
        )

      assert_receive {:overlap_shim_ready, ^held_buf}

      state_0 = attach_session(make_state(dir), session_id, session)

      state_0 = %{
        state_0
        | workspace:
            SessionState.activate_buffer(state_0.workspace, %Buffers{
              active: nil,
              list: [held_buf],
              active_index: 0
            })
      }

      # Prepare Move 1 (X -> Y), then arm the staging gate before starting execution.
      state_1 = ProjectMove.submit_target(state_0, canon_y)

      assert_receive {:project_move_event,
                      {:prepared, _, ^session_id, ^canon_y, :prompt, {:ready, _, _}} = prep_1}

      :atomics.put(hold_scan, 1, 1)
      moving_1_state = ProjectMove.receive_event(state_1, prep_1)
      assert_receive {:overlap_staging_held, ^held_buf}

      # While Move 1 is held staging, Move 2 stays in X and returns {:unchanged, 0}.
      state_2 = ProjectMove.handle_tool_request(moving_1_state, session_id, canon_x, false)

      assert_receive {:project_move_event,
                      {:prepared, _, ^session_id, ^canon_x, :tool, {:ready, _, _}} = prep_2}

      moving_2_state = ProjectMove.receive_event(state_2, prep_2)

      assert_receive {:project_move_event,
                      {:moved, %{commit_receipt: {:unchanged, 0}}, ^session_id, ^canon_x, :tool,
                       {:ok, ^canon_x, false, false}} = moved_2}

      after_noop_2 = ProjectMove.receive_event(moving_2_state, moved_2)
      assert ProjectMove.moving_session?(after_noop_2, session)

      # Release Move 1: it commits Y ({:committed, 1}) and supersedes Move 2's same-folder no-op.
      send(held_buf, :proceed_overlap_staging)

      assert_receive {:project_move_event,
                      {:moved, %{commit_receipt: {:committed, 1}}, ^session_id, ^canon_y, :prompt,
                       {:ok, ^canon_y, false, false}} = moved_1}

      after_commit_1 = ProjectMove.receive_event(after_noop_2, moved_1)

      assert after_commit_1.workspace.file_tree.project_root == canon_y

      assert after_commit_1.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_y)}."

      assert Session.working_folder(session) == {:project, canon_y}
      refute ProjectMove.moving_session?(after_commit_1, session)
    end

    test "applies moves from a replacement Session pid under the same conversation ID even when its commit counter resets",
         %{tmp_dir: dir} do
      session_id = "session-replacement-#{System.unique_integer([:positive])}"
      proj_a = Path.join(dir, "replace-proj-a")
      proj_b = Path.join(dir, "replace-proj-b")
      proj_c = Path.join(dir, "replace-proj-c")
      proj_d = Path.join(dir, "replace-proj-d")

      for proj <- [proj_a, proj_b, proj_c, proj_d] do
        File.mkdir_p!(Path.join(proj, ".git"))
      end

      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)
      {:ok, canon_d} = Minga.Project.Root.canonical_path(proj_d)

      session_1 =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      state_0 = attach_session(make_state(dir), session_id, session_1)
      state_1 = state_0 |> ProjectMove.submit_target(canon_b) |> await_event() |> await_event()
      assert state_1.workspace.file_tree.project_root == canon_b

      state_2 = state_1 |> ProjectMove.submit_target(canon_c) |> await_event() |> await_event()
      assert state_2.workspace.file_tree.project_root == canon_c
      assert Session.move_commit_seq(session_1) == 2

      stop_and_wait(session_1)

      session_2 =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_c}, project_root: canon_c]
        )

      assert Session.move_commit_seq(session_2) == 0

      state_reattached =
        Conversations.update(state_2, session_id, &Conversation.attach(&1, session_2))

      state_3 =
        state_reattached |> ProjectMove.submit_target(canon_d) |> await_event() |> await_event()

      assert Session.move_commit_seq(session_2) == 1
      assert Session.working_folder(session_2) == {:project, canon_d}
      assert state_3.workspace.file_tree.project_root == canon_d

      assert state_3.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_d)}."
    end

    test "uses atomic working_folder_snapshot on timeout recovery and rejects unsequenced or stale recovered moves",
         %{tmp_dir: dir} do
      session_id = "session-atomic-reconcile-#{System.unique_integer([:positive])}"
      proj_a = Path.join(dir, "atomic-proj-a")
      proj_b = Path.join(dir, "atomic-proj-b")
      proj_c = Path.join(dir, "atomic-proj-c")

      for proj <- [proj_a, proj_b, proj_c] do
        File.mkdir_p!(Path.join(proj, ".git"))
      end

      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Interleaved commit before timeout recovery runs: atomic snapshot returns {canon_c, 2},
      # which differs from Move 1's canon_b so Move 1 never pairs canon_b with seq 2.
      interleaved_shim =
        spawn_link(fn ->
          interleaved_timeout_shim_loop(%{
            folder: {:project, canon_a},
            seq: 0,
            fence_token: :shim_token,
            interleaved_folder: {:project, canon_c},
            interleaved_seq: 2
          })
        end)

      on_exit(fn -> Process.exit(interleaved_shim, :kill) end)

      assert {:error, :move_timed_out} =
               ProjectMove.execute_move_io(
                 interleaved_shim,
                 {:project, canon_a},
                 {:existing, canon_b},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 session_call_opts: [timeout: 20, probe_timeout: 500]
               )

      # Unsequenced or missing-receipt {:moved, ...} cannot overwrite a newer sequenced commit.
      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_a}, project_root: canon_a]
        )

      state_0 = attach_session(make_state(dir), session_id, session)

      newer_moved =
        {:moved,
         %{ref: make_ref(), session: session, idle_gen: 0, commit_receipt: {:committed, 2}},
         session_id, canon_c, :prompt, {:ok, canon_c, false, false}}

      state_1 = ProjectMove.receive_event(state_0, newer_moved)
      assert state_1.workspace.file_tree.project_root == canon_c

      unsequenced_moved =
        {:moved, %{ref: make_ref(), session: session, idle_gen: 0, commit_receipt: :reconciled},
         session_id, canon_b, :prompt, {:ok, canon_b, false, false}}

      state_2 = ProjectMove.receive_event(state_1, unsequenced_moved)
      assert state_2.workspace.file_tree.project_root == canon_c

      assert state_2.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_c)}."
    end

    test "keeps chat and files in Scratch when a collision appears during provider startup and retries after clearing it",
         %{tmp_dir: dir} do
      session_id = "session-scratch-sync-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule ScratchNotes do end\n")

      target_dir = Path.join(dir, "scratch-sync-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          File.write!(Path.join(canon_target, "notes.ex"), "existing collision\n")
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:scratch_sync_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      after_state =
        prompted
        |> ProjectMove.confirm_scratch_move(pending, true)
        |> await_event()

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "notes.ex")) == "defmodule ScratchNotes do end\n"
      assert File.read!(Path.join(canon_target, "notes.ex")) == "existing collision\n"
      assert after_state.shell_runtime.state.notice.message =~ "already exists"
      refute ProjectMove.moving_session?(after_state, session)

      File.rm!(Path.join(canon_target, "notes.ex"))

      retried_prompt = after_state |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: retry_pending}}}} =
               retried_prompt.shell_runtime.state.modal

      retried_state =
        retried_prompt
        |> ProjectMove.confirm_scratch_move(retry_pending, true)
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert retried_state.workspace.file_tree.project_root == canon_target
      assert File.read!(Path.join(canon_target, "notes.ex")) == "defmodule ScratchNotes do end\n"
      refute File.exists?(scratch_dir)
    end

    test "keeps chat and updated files in Scratch when a Scratch file is saved during provider startup and transfers the update on retry",
         %{tmp_dir: dir} do
      session_id = "session-scratch-save-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "notes.ex")
      File.write!(scratch_file, "defmodule ScratchNotes do\n  def version, do: 1\nend\n")

      target_dir = Path.join(dir, "scratch-save-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      starts = :atomics.new(1, [])
      updated_contents = "defmodule ScratchNotes do\n  def version, do: 2\nend\n"

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          File.write!(scratch_file, updated_contents)
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:scratch_save_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      after_state =
        prompted
        |> ProjectMove.confirm_scratch_move(pending, true)
        |> await_event()

      assert Session.working_folder(session) == scratch
      assert File.read!(scratch_file) == updated_contents
      refute File.exists?(Path.join(canon_target, "notes.ex"))
      refute Enum.any?(File.ls!(canon_target), &String.starts_with?(&1, ".minga-stage-"))
      assert after_state.shell_runtime.state.notice.message =~ "changed"
      refute ProjectMove.moving_session?(after_state, session)

      retried_prompt = after_state |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: retry_pending}}}} =
               retried_prompt.shell_runtime.state.modal

      retried_state =
        retried_prompt
        |> ProjectMove.confirm_scratch_move(retry_pending, true)
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert retried_state.workspace.file_tree.project_root == canon_target
      assert File.read!(Path.join(canon_target, "notes.ex")) == updated_contents
      refute File.exists?(scratch_dir)
    end

    test "applies authoritative commit and runs accepted scratch transfer when Session settles after a move timeout",
         %{tmp_dir: dir} do
      session_id = "session-settle-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule SettledNotes do end\n")

      target_dir = Path.join(dir, "settle-scratch-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:settle_provider_restarting, self()})

          receive do
            :proceed_settle_restart -> :ok
          end
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:settle_scratch_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + 10_000
          ]
        )

      assert_receive {:settle_provider_restarting, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      during_timeout = ProjectMove.receive_event(moving_state, timed_out_evt)
      assert ProjectMove.moving_session?(during_timeout, session)

      send(gate_pid, :proceed_settle_restart)

      assert_receive {:project_move_event,
                      {:settled, _, ^session_id, {:committed, {:ok, ^canon_target, false, true}}} =
                        settled_evt}

      settled_state = ProjectMove.receive_event(during_timeout, settled_evt)

      refute ProjectMove.moving_session?(settled_state, session)
      assert Session.working_folder(session) == {:project, canon_target}
      assert settled_state.workspace.file_tree.project_root == canon_target
      assert File.read!(Path.join(canon_target, "notes.ex")) == "defmodule SettledNotes do end\n"
      refute File.exists?(scratch_dir)
    end

    test "retains a single pending_folder_resyncs entry without duplicating into retained_timeout_resyncs when move_timed_out settles as :not_committed",
         %{tmp_dir: dir} do
      session_id = "session-timeout-not-committed-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule UncommittedNotes do end\n")

      target_dir = Path.join(dir, "uncommitted-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:rollback_provider_restarting, self()})

          receive do
            :abort_restart -> {:error, :provider_aborted}
          end
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:timeout_not_committed_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      ref = pending.request_id

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [timeout: 40, probe_timeout: 40]
        )

      assert_receive {:rollback_provider_restarting, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      during_timeout = ProjectMove.receive_event(moving_state, timed_out_evt)

      assert {:timeout_pending, ^ref, ^canon_target, true} =
               during_timeout.agent_connection.pending_folder_resyncs[session_id]

      assert Map.get(during_timeout.agent_connection.retained_timeout_resyncs, session_id, []) ==
               []

      send(gate_pid, :abort_restart)

      assert_receive {:project_move_event, {:settled, _, ^session_id, :not_committed} = settled}

      after_settled = ProjectMove.receive_event(during_timeout, settled)

      assert {:timeout_pending, ^ref, ^canon_target, true} =
               after_settled.agent_connection.pending_folder_resyncs[session_id]

      assert Map.get(after_settled.agent_connection.retained_timeout_resyncs, session_id, []) ==
               []

      assert Map.get(
               after_settled.agent_connection.retained_early_exit_scratch_checks,
               session_id,
               []
             ) == []

      after_resync = await_event(after_settled)

      assert after_resync.agent_connection.pending_folder_resyncs == %{}
      assert after_resync.agent_connection.retained_timeout_resyncs == %{}
      assert after_resync.agent_connection.early_exit_scratch_checks == %{}
      assert Session.working_folder(session) == scratch
      assert File.exists?(Path.join(scratch_dir, "notes.ex"))
    end

    test "correlates late settle_probe scratch transfer across Session restart even when replacement reconciliation lands first",
         %{tmp_dir: dir} do
      session_id = "session-settle-after-restart-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule RestartSettledNotes do end\n")

      target_dir = Path.join(dir, "restart-settle-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:settle_restart_blocked, self()})

          receive do
            :proceed_settle_restart -> :ok
          end
        end
      end

      old_session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:settle_restart_old_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, old_session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      ref = pending.request_id

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + 10_000
          ]
        )

      assert_receive {:settle_restart_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      during_timeout = ProjectMove.receive_event(moving_state, timed_out_evt)

      send(gate_pid, :proceed_settle_restart)

      assert_receive {:project_move_event,
                      {:settled, _settled_attempt, ^session_id,
                       {:committed, {:ok, ^canon_target, false, true}}} = settled_evt}

      assert File.read!(Path.join(canon_target, "notes.ex")) ==
               "defmodule RestartSettledNotes do end\n"

      refute File.exists?(scratch_dir)

      # Deliver Session replacement and folder reconciliation BEFORE the completed settlement event.
      new_session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_target}, project_root: canon_target]
        )

      restarted_state =
        during_timeout
        |> Conversations.update(session_id, &Conversation.attach(&1, new_session))
        |> ProjectMove.session_restarted(session_id, old_session, new_session)

      reconciled_state = await_event(restarted_state)

      assert reconciled_state.workspace.file_tree.project_root == canon_target

      assert reconciled_state.shell_runtime.state.notice.message =~
               "waiting for scratch file transfer"

      refute reconciled_state.shell_runtime.state.notice.message =~ "remain in Scratch"
      assert Map.has_key?(reconciled_state.agent_connection.scratch_transfer_watches, ref)

      final_state = ProjectMove.receive_event(reconciled_state, settled_evt)

      assert final_state.shell_runtime.state.notice.message ==
               "Moved chat and scratch files to #{Project.collapse_home(canon_target)}."

      assert final_state.workspace.file_tree.project_root == canon_target

      assert {:ok, %Conversation{project_root: ^canon_target}} =
               Conversations.fetch(final_state, session_id)

      assert EditorState.scratch_transferred?(final_state, session_id)
      assert final_state.agent_connection.scratch_transfer_watches == %{}
      assert final_state.agent_connection.pending_folder_resyncs == %{}
      assert final_state.agent_connection.early_exit_scratch_checks == %{}
      assert final_state.agent_connection.retained_timeout_resyncs == %{}

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               final_state.feedback.notifications
             ).items == []
    end

    test "late settle_probe transfer after replacement moved elsewhere preserves live session folder, reports truthfully, and ignores closed conversations",
         %{tmp_dir: dir} do
      session_id = "session-settle-other-dest-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule OtherDestNotes do end\n")

      proj_a = Path.join(dir, "settle-other-a")
      proj_b = Path.join(dir, "settle-other-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:other_dest_blocked, self()})

          receive do
            :proceed_other_dest -> :ok
          end
        end
      end

      old_session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:settle_other_dest_old, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, old_session)
      prompted = state_0 |> ProjectMove.submit_target(canon_a) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + 10_000
          ]
        )

      assert_receive {:other_dest_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_a, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      during_timeout = ProjectMove.receive_event(moving_state, timed_out_evt)

      send(gate_pid, :proceed_other_dest)

      assert_receive {:project_move_event,
                      {:settled, _settled_attempt, ^session_id,
                       {:committed, {:ok, ^canon_a, false, true}}} = settled_evt}

      # Replacement session is already in proj_b.
      new_session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_b}, project_root: canon_b]
        )

      reconciled_state =
        during_timeout
        |> Conversations.update(session_id, &Conversation.attach(&1, new_session))
        |> ProjectMove.session_restarted(session_id, old_session, new_session)
        |> await_event()

      assert reconciled_state.workspace.file_tree.project_root == canon_b

      final_state = ProjectMove.receive_event(reconciled_state, settled_evt)

      assert final_state.workspace.file_tree.project_root == canon_b

      assert {:ok, %Conversation{project_root: ^canon_b}} =
               Conversations.fetch(final_state, session_id)

      assert final_state.shell_runtime.state.notice.message ==
               "Moved scratch files to #{Project.collapse_home(canon_a)}; chat remains in #{Project.collapse_home(canon_b)}."

      assert EditorState.scratch_transferred?(final_state, session_id)
      assert final_state.agent_connection.scratch_transfer_watches == %{}

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               final_state.feedback.notifications
             ).items == []

      # Delivering settlement for a closed/removed conversation is a safe no-op.
      closed_state = Conversations.close(reconciled_state, session_id)

      assert ProjectMove.receive_event(closed_state, settled_evt).agent_connection.scratch_transfer_watches ==
               %{}
    end

    test "late settle_probe :not_committed after replacement confirmed destination reports unmoved scratch cleanly",
         %{tmp_dir: dir} do
      session_id =
        "session-settle-uncommitted-after-restart-#{System.unique_integer([:positive])}"

      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "notes.ex"), "defmodule StaysInScratch do end\n")

      target_dir = Path.join(dir, "restart-uncommitted-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:uncommitted_restart_blocked, self()})

          receive do
            :proceed_uncommitted_restart -> :ok
          end
        end
      end

      old_session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:settle_uncommitted_old, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, old_session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [timeout: 40, probe_timeout: 40]
        )

      assert_receive {:uncommitted_restart_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      during_timeout = ProjectMove.receive_event(moving_state, timed_out_evt)

      send(gate_pid, :proceed_uncommitted_restart)

      assert_receive {:project_move_event,
                      {:settled, _settled_attempt, ^session_id, :not_committed} = settled_evt}

      new_session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_target}, project_root: canon_target]
        )

      reconciled_state =
        during_timeout
        |> Conversations.update(session_id, &Conversation.attach(&1, new_session))
        |> ProjectMove.session_restarted(session_id, old_session, new_session)
        |> await_event()

      final_state = ProjectMove.receive_event(reconciled_state, settled_evt)

      assert final_state.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_target)}, but scratch files were not moved and remain in Scratch."

      refute EditorState.scratch_transferred?(final_state, session_id)
      assert final_state.agent_connection.scratch_transfer_watches == %{}

      assert [%{title: title}] =
               MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                 final_state.feedback.notifications
               ).items

      assert title =~ "scratch files were not moved and remain in Scratch"
    end

    test "delayed working_folder_changed from an earlier move does not rewind workspace after a newer move completes",
         %{tmp_dir: dir} do
      session_id = "session-delayed-wfc-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "delayed-wfc-source")
      proj_a = Path.join(dir, "delayed-wfc-a")
      proj_b = Path.join(dir, "delayed-wfc-b")
      proj_c = Path.join(dir, "delayed-wfc-c")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      File.mkdir_p!(Path.join(proj_c, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)
      {:ok, canon_c} = Minga.Project.Root.canonical_path(proj_c)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      :ok = Session.subscribe(session)
      state_0 = attach_session(make_state(dir), session_id, session)

      # Move 1 completes to proj_a; hold its {:working_folder_changed, session_id, {:project, canon_a}} event.
      after_move_1 =
        state_0
        |> ProjectMove.submit_target(canon_a)
        |> await_event()
        |> await_event()

      assert_receive {:agent_event, ^session,
                      {:working_folder_changed, ^session_id, {:project, ^canon_a}}}

      assert after_move_1.workspace.file_tree.project_root == canon_a

      # Move 2 completes to proj_b.
      after_move_2 =
        after_move_1
        |> ProjectMove.submit_target(canon_b)
        |> await_event()
        |> await_event()

      assert_receive {:agent_event, ^session,
                      {:working_folder_changed, ^session_id, {:project, ^canon_b}}}

      assert after_move_2.workspace.file_tree.project_root == canon_b

      assert {:ok, %Conversation{project_root: ^canon_b}} =
               Conversations.fetch(after_move_2, session_id)

      # Deliver the held Move 1 folder event: confirms against Session and never rewinds to proj_a.
      after_delayed =
        after_move_2
        |> ProjectMove.working_folder_changed(session, session_id, {:project, canon_a})
        |> await_event()

      assert after_delayed.workspace.file_tree.project_root == canon_b

      assert {:ok, %Conversation{project_root: ^canon_b}} =
               Conversations.fetch(after_delayed, session_id)

      # A genuinely newer external Session.change_working_folder still confirms and updates cleanly.
      assert :ok = Session.change_working_folder(session, {:project, canon_c})

      assert_receive {:agent_event, ^session,
                      {:working_folder_changed, ^session_id, {:project, ^canon_c}}}

      after_external =
        after_delayed
        |> ProjectMove.working_folder_changed(session, session_id, {:project, canon_c})
        |> await_event()

      assert after_external.workspace.file_tree.project_root == canon_c

      assert {:ok, %Conversation{project_root: ^canon_c}} =
               Conversations.fetch(after_external, session_id)
    end

    test "duplicate working_folder_changed for already-settled Move A arriving while Move B is executing does not poison confirmed_folder_seqs",
         %{tmp_dir: dir} do
      session_id = "session-dup-wfc-while-executing-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "dup-wfc-source")
      proj_a = Path.join(dir, "dup-wfc-a")
      proj_b = Path.join(dir, "dup-wfc-b")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      parent = self()

      session =
        spawn(fn -> deferred_cwf_session_loop(parent, {:project, canon_source}, 0, nil) end)

      on_exit(fn -> send(session, :stop) end)

      state_0 = attach_session(make_state(dir), session_id, session)

      # Move A completes to proj_a (commit_seq = 1), holding its working_folder_changed(canon_a).
      after_move_a =
        state_0
        |> ProjectMove.submit_target(canon_a)
        |> await_event()
        |> await_event()

      assert after_move_a.workspace.file_tree.project_root == canon_a

      # Start Move B to proj_b and hold its :change_working_folder reply while snapshot still returns canon_a at seq 1.
      send(session, :hold_next_cwf)

      executing_b =
        after_move_a
        |> ProjectMove.submit_target(canon_b)
        |> await_event()

      assert_receive {:cwf_held, {:project, ^canon_b}}

      {ref_b, ^session, _mon, _src, ^canon_b, false, :executing} =
        executing_b.agent_connection.in_flight_project_moves[session_id]

      attempt_seq_b = executing_b.agent_connection.project_move_attempt_seqs[ref_b]
      assert is_integer(attempt_seq_b)

      # Deliver the delayed Move A working_folder_changed(canon_a) while Move B is still executing:
      # Session returns {canon_a, 1} == current_seq, so confirmed_folder_seqs must not jump past attempt_seq_b.
      after_dup_wfc =
        executing_b
        |> ProjectMove.working_folder_changed(session, session_id, {:project, canon_a})
        |> await_event()

      assert Map.get(after_dup_wfc.agent_connection.confirmed_folder_seqs, session_id, 0) <
               attempt_seq_b

      refute EditorState.watched_move_stale?(after_dup_wfc, session_id, ref_b)

      # Release Move B and verify it completes cleanly in proj_b.
      send(session, :release_held_cwf)

      final_state = await_event(after_dup_wfc)
      assert GenServer.call(session, :working_folder) == {:project, canon_b}
      assert final_state.workspace.file_tree.project_root == canon_b
    end

    test "never deletes the destination directory when moving an empty scratch directory into itself by direct path or symlink",
         %{tmp_dir: dir} do
      for mode <- [:direct, :symlink] do
        session_id = "session-empty-self-#{mode}-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)
        {:ok, canon_scratch} = Minga.Project.Root.canonical_path(scratch_dir)

        session =
          start_session(
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        submitted_path =
          case mode do
            :direct ->
              scratch_dir

            :symlink ->
              alias_path = Path.join(dir, "scratch-alias-#{System.unique_integer([:positive])}")
              File.ln_s!(scratch_dir, alias_path)
              alias_path
          end

        state_0 = attach_session(make_state(dir), session_id, session)

        final_state =
          state_0
          |> ProjectMove.submit_target(submitted_path)
          |> await_event()
          |> await_event()

        assert File.dir?(scratch_dir)
        assert File.dir?(canon_scratch)
        assert Session.working_folder(session) == {:folder, canon_scratch}
        assert final_state.workspace.file_tree.project_root == canon_scratch
        refute ProjectMove.moving_session?(final_state, session)
      end
    end

    test "records observed_seq on unchanged commits so delayed older commits cannot briefly activate the wrong project",
         %{tmp_dir: dir} do
      session_id = "session-unchanged-seq-#{System.unique_integer([:positive])}"
      proj_a = Path.join(dir, "unchanged-proj-a")
      proj_b = Path.join(dir, "unchanged-proj-b")
      File.mkdir_p!(Path.join(proj_a, ".git"))
      File.mkdir_p!(Path.join(proj_b, ".git"))
      {:ok, canon_a} = Minga.Project.Root.canonical_path(proj_a)
      {:ok, canon_b} = Minga.Project.Root.canonical_path(proj_b)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_b}, project_root: canon_b]
        )

      state_0 = attach_session(make_state(dir), session_id, session)

      unchanged_2 =
        {:moved,
         %{ref: make_ref(), session: session, idle_gen: 0, commit_receipt: {:unchanged, 2}},
         session_id, canon_b, :tool, {:ok, canon_b, false, false}}

      state_1 = ProjectMove.receive_event(state_0, unchanged_2)
      assert state_1.workspace.file_tree.project_root == canon_b

      delayed_commit_1 =
        {:moved,
         %{ref: make_ref(), session: session, idle_gen: 0, commit_receipt: {:committed, 1}},
         session_id, canon_a, :prompt, {:ok, canon_a, false, false}}

      state_2 = ProjectMove.receive_event(state_1, delayed_commit_1)
      assert state_2.workspace.file_tree.project_root == canon_b

      assert state_2.shell_runtime.state.notice.message ==
               "Moved chat to #{Project.collapse_home(canon_b)}."
    end

    test "does not transfer scratch files using a concurrent same-destination move's commit receipt",
         %{tmp_dir: dir} do
      session_id = "session-same-dest-token-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "keep_in_scratch.ex")
      File.write!(scratch_file, "still in scratch\n")

      target_dir = Path.join(dir, "same-dest-token-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      # Part A: immediate probe (reconcile_distinct_commit) refuses when destination matches
      # another move's commit (commit_token not recorded in Session).
      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      other_token_shim =
        spawn_link(fn ->
          interleaved_timeout_shim_loop(%{
            folder: scratch,
            fence_token: :shim_token,
            interleaved_folder: {:project, canon_target},
            interleaved_seq: 1
          })
        end)

      on_exit(fn -> Process.exit(other_token_shim, :kill) end)

      assert {:error, :move_timed_out} =
               ProjectMove.execute_move_io(
                 other_token_shim,
                 scratch,
                 {:existing, canon_target},
                 true,
                 session_id: session_id,
                 review_context: clean_context,
                 session_call_opts: [timeout: 20, probe_timeout: 500]
               )

      assert File.read!(scratch_file) == "still in scratch\n"
      refute File.exists?(Path.join(canon_target, "keep_in_scratch.ex"))

      # Part B: settle probe against a real Session refuses Move 1 (move_files?: true) after
      # Move 1 rolls back and Move 2 (move_files?: false) commits the same destination.
      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:same_dest_move_1_blocked, self()})

          receive do
            :proceed_same_dest_move_1 -> :ok
          end
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:same_dest_token_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_1 =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [timeout: 40, probe_timeout: 40]
        )

      assert_receive {:same_dest_move_1_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_1}

      # Release Move 1 so its expired deadline rolls back cleanly, then commit Move 2 with
      # move_files?: false to the same destination before Move 1's settle probe runs.
      send(gate_pid, :proceed_same_dest_move_1)

      after_move_2 =
        prompted
        |> ProjectMove.confirm_scratch_move(pending, false)
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert Session.move_commit_seq(session) == 1
      assert after_move_2.workspace.file_tree.project_root == canon_target

      _during_probe = ProjectMove.receive_event(moving_1, timed_out_1)

      assert_receive {:project_move_event, {:settled, _, ^session_id, :not_committed} = settled_1}

      final_state = ProjectMove.receive_event(after_move_2, settled_1)
      refute ProjectMove.moving_session?(final_state, session)
      assert File.read!(scratch_file) == "still in scratch\n"
      refute File.exists?(Path.join(canon_target, "keep_in_scratch.ex"))
    end

    test "preserves superseded commit outcome and reports where scratch files remain when Move 2 moves the chat before Move 1 settles",
         %{tmp_dir: dir} do
      session_id = "session-superseded-settle-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "notes.ex")
      File.write!(scratch_file, "from scratch\n")

      proj_1 = Path.join(dir, "superseded-settle-proj-1")
      proj_2 = Path.join(dir, "superseded-settle-proj-2")
      File.mkdir_p!(Path.join(proj_1, ".git"))
      File.mkdir_p!(Path.join(proj_2, ".git"))
      {:ok, canon_1} = Minga.Project.Root.canonical_path(proj_1)
      {:ok, canon_2} = Minga.Project.Root.canonical_path(proj_2)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:superseded_move_1_blocked, self()})

          receive do
            :proceed_superseded_move_1 -> :ok
          end
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:superseded_settle_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_1) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_1 =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + 10_000
          ]
        )

      assert_receive {:superseded_move_1_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_1, :prompt, {:error, :move_timed_out}} =
                        timed_out_1}

      # Release Move 1 so it commits canon_1 (seq 1), then move the chat to canon_2 (seq 2)
      # before Move 1's settle probe queries Session.
      send(gate_pid, :proceed_superseded_move_1)

      after_move_2 =
        state_0
        |> ProjectMove.handle_tool_request(session_id, canon_2, false)
        |> await_event()
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_2}
      assert Session.move_commit_seq(session) == 2
      assert after_move_2.workspace.file_tree.project_root == canon_2

      _during_probe = ProjectMove.receive_event(moving_1, timed_out_1)

      assert_receive {:project_move_event,
                      {:settled, %{commit_receipt: {:committed, 1}}, ^session_id,
                       {:committed, {:error, {:superseded_scratch_transfer, ^scratch, _}}}} =
                        settled_1}

      final_state = ProjectMove.receive_event(after_move_2, settled_1)

      refute ProjectMove.moving_session?(final_state, session)
      assert Session.working_folder(session) == {:project, canon_2}
      assert final_state.workspace.file_tree.project_root == canon_2
      assert File.read!(scratch_file) == "from scratch\n"
      refute File.exists?(Path.join(canon_1, "notes.ex"))
      refute File.exists?(Path.join(canon_2, "notes.ex"))

      assert [%{level: :error, title: title, body: body}] =
               final_state.feedback.notifications.items

      assert title =~ "Could not finish scratch transfer"
      assert body =~ Project.collapse_home(canon_2)
      assert body =~ Project.collapse_home(scratch_dir)
    end

    test "refuses scratch transfer with :destination_changed while preserving committed move when destination directory is replaced before settlement",
         %{tmp_dir: dir} do
      session_id = "session-dest-replaced-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "notes.ex")
      File.write!(scratch_file, "keep safe\n")

      target_dir = Path.join(dir, "dest-replaced-target")
      moved_away = Path.join(dir, "dest-replaced-original")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:dest_replace_blocked, self()})

          receive do
            :proceed_dest_replace -> :ok
          end
        end
      end

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: PostCommitHookProvider,
           persist?: false,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [
             working_folder: scratch,
             project_root: scratch_dir,
             on_start: on_start
           ]},
          id: {:dest_replace_session, System.unique_integer([:positive])}
        )

      state_0 = attach_session(make_state(dir), session_id, session)
      prompted = state_0 |> ProjectMove.submit_target(canon_target) |> await_event()

      assert {:prompt,
              %{prompt_ui: %{handler: MoveToProjectConfirm, context: %{pending: pending}}}} =
               prompted.shell_runtime.state.modal

      moving_state =
        ProjectMove.confirm_scratch_move(prompted, pending, true,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + 10_000
          ]
        )

      assert_receive {:dest_replace_blocked, gate_pid}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^canon_target, :prompt, {:error, :move_timed_out}} =
                        timed_out_evt}

      # Release Session so it commits canon_target, then replace canon_target on disk
      # before the settle probe runs scratch transfer.
      send(gate_pid, :proceed_dest_replace)
      assert {:project, ^canon_target} = Session.working_folder(session)

      File.rename!(canon_target, moved_away)
      File.mkdir_p!(Path.join(canon_target, ".git"))

      during_probe = ProjectMove.receive_event(moving_state, timed_out_evt)

      assert_receive {:project_move_event,
                      {:settled, %{commit_receipt: {:committed, 1}}, ^session_id,
                       {:committed, {:error, {:destination_changed, ^canon_target}}}} =
                        settled_evt}

      final_state = ProjectMove.receive_event(during_probe, settled_evt)

      refute ProjectMove.moving_session?(final_state, session)
      assert Session.working_folder(session) == {:project, canon_target}
      assert final_state.workspace.file_tree.project_root == canon_target
      assert File.read!(scratch_file) == "keep safe\n"
      refute File.exists?(Path.join(canon_target, "notes.ex"))

      assert [%{level: :error, title: title, body: body}] =
               final_state.feedback.notifications.items

      assert title =~ "Moved chat to"
      assert title =~ "scratch transfer failed"
      assert body =~ "changed or disappeared"
    end

    test "unreviewed_edits?/3 short-circuits when no review is pending and uses worker-captured prefixes for mounted reviews",
         %{tmp_dir: dir} do
      session_id = "session-editor-prefixes-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "editor-proj")
      sibling = Path.join(dir, "editor-proj-other")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(sibling, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_sibling} = Minga.Project.Root.canonical_path(sibling)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      state = attach_session(make_state(dir), session_id, session)

      # With no mounted pending entries, unreviewed_edits?/3 short-circuits without inspecting source.
      refute ProjectMove.unreviewed_edits?(
               state,
               session_id,
               {:project, Path.join(dir, "missing-repo-never-inspected")}
             )

      # Mount a TaskReview whose pending edit lives only in sibling (outside canon_source).
      buf_win_id =
        Enum.find_value(state.workspace.windows.map, fn
          {win_id, %{content: {:buffer, _buf}}} -> win_id
          _other -> nil
        end)

      {:ok, %{content: {:buffer, active_buf}}} =
        MingaEditor.State.Windows.fetch(state.workspace.windows, buf_win_id)

      outside_path = Path.join(canon_sibling, "outside.ex")
      inside_path = Path.join(canon_source, "inside.ex")

      outside_review = %TaskReview{
        task: session_id,
        title: "Review",
        pending: [{{active_buf, {:step, "s1"}}, outside_path, {0, 0}, nil, {false, nil, nil}}]
      }

      outside_workspace =
        SessionState.put_feature_state(
          state.workspace,
          :builtin,
          :task_review,
          {outside_review, {active_buf, buf_win_id, nil, nil, nil}, nil, nil, nil}
        )

      outside_state = %{state | workspace: outside_workspace}

      # Worker open check captures canon_prefixes and delivers {:ok, source, canon_prefixes}.
      _ = ProjectMove.open(outside_state)

      assert_receive {:project_move_event,
                      {:open_checked, ^session_id, ^session,
                       {:ok, {:project, ^canon_source}, canon_prefixes}}}

      assert canon_prefixes == [canon_source <> "/"]
      refute ProjectMove.unreviewed_edits?(outside_state, session_id, canon_prefixes)

      inside_review = %TaskReview{
        outside_review
        | pending: [{{active_buf, {:step, "s2"}}, inside_path, {0, 0}, nil, {false, nil, nil}}]
      }

      inside_workspace =
        SessionState.put_feature_state(
          state.workspace,
          :builtin,
          :task_review,
          {inside_review, {active_buf, buf_win_id, nil, nil, nil}, nil, nil, nil}
        )

      inside_state = %{state | workspace: inside_workspace}
      assert ProjectMove.unreviewed_edits?(inside_state, session_id, canon_prefixes)
    end

    test "refuses and cleans up newly created directory and .git repo when a refreshed check detects a late pending edit",
         %{tmp_dir: dir} do
      session_id = "session-mid-create-race-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "mid-create-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      late_file = Path.join(canon_source, "mid_create.ex")
      File.write!(late_file, "initial\n")
      late_buf = start_supervised!({BufferProcess, file_path: late_file}, id: :mid_create_buf)

      initial_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      parent_missing = Path.join(dir, "new-parent")
      nested_target = Path.join(parent_missing, "mid-create-target")

      # Simulate an edit arriving in a newly opened buffer while ensure_project_dir was running.
      refresh_fn = fn ->
        :ok =
          BufferProcess.apply_edit(
            late_buf,
            0,
            0,
            0,
            0,
            "late ",
            EditSource.minga(session_id, "mid-create-call")
          )

        %{initial_context | buffers: [late_buf]}
      end

      assert {:error, {:unreviewed_edits, "mid-create-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, nested_target},
                 false,
                 session_id: session_id,
                 review_context: initial_context,
                 refresh_review_context: refresh_fn
               )

      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(nested_target)
      refute File.exists?(parent_missing)
      assert File.dir?(dir)

      # Also verify refresh failure fails closed without leaving an orphaned directory.
      orphan_target = Path.join(dir, "refresh-fail-target")

      assert {:error, {:review_unavailable, "mid-create-source"} = refresh_err} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, orphan_target},
                 false,
                 session_id: session_id,
                 review_context: initial_context,
                 refresh_review_context: fn -> {:error, :refresh_failed} end
               )

      assert ProjectMove.format_error(refresh_err) =~ "persisted review state is unreadable"
      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(orphan_target)
    end

    test "keeps chat and files in Scratch on a pre-commit collision, preserves destination files, and succeeds after clearing collision",
         %{tmp_dir: dir} do
      session_id = "session-post-commit-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      scratch_file = Path.join(scratch_dir, "notes.ex")
      File.write!(scratch_file, "defmodule Notes do end\n")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target_dir = Path.join(dir, "post-commit-target")

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # After target_dir is created and before Session commits,
      # create a colliding file and a non-colliding file inside target_dir.
      refresh_fn = fn ->
        if File.dir?(target_dir) do
          File.write!(Path.join(target_dir, "notes.ex"), "existing target file\n")
          File.write!(Path.join(target_dir, "already_there.ex"), "keep me\n")
        end

        clean_context
      end

      assert {:error, {:collision, colliding}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, target_dir},
                 true,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: refresh_fn
               )

      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)
      assert colliding == Path.join(canon_target, "notes.ex")
      assert Session.working_folder(session) == scratch
      assert File.dir?(canon_target)
      refute File.exists?(Path.join(canon_target, ".git"))
      assert File.read!(Path.join(canon_target, "already_there.ex")) == "keep me\n"
      assert File.read!(Path.join(canon_target, "notes.ex")) == "existing target file\n"
      assert File.read!(scratch_file) == "defmodule Notes do end\n"

      File.rm!(Path.join(canon_target, "notes.ex"))

      assert {:ok, ^canon_target, false, true} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_target},
                 true,
                 session_id: session_id,
                 review_context: clean_context
               )

      # Rollback removed the `.git` directory created by the refused attempt, so
      # retrying as an existing directory promotes into a folder workspace.
      assert Session.working_folder(session) == {:folder, canon_target}
      assert File.read!(Path.join(canon_target, "already_there.ex")) == "keep me\n"
      assert File.read!(Path.join(canon_target, "notes.ex")) == "defmodule Notes do end\n"
      refute File.exists?(scratch_file)
    end

    test "never deletes a pre-existing directory or concurrently added file on late refusal", %{
      tmp_dir: dir
    } do
      session_id = "session-preexisting-dir-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "preexisting-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      late_file = Path.join(canon_source, "late.ex")
      File.write!(late_file, "initial\n")
      late_buf = start_supervised!({BufferProcess, file_path: late_file}, id: :preexisting_buf)

      :ok =
        BufferProcess.apply_edit(
          late_buf,
          0,
          0,
          0,
          0,
          "pending ",
          EditSource.minga(session_id, "late-call")
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Case 1: Target directory appeared with a file before create_missing_dirs ran.
      raced_dir = Path.join(dir, "raced-existing-dir")
      File.mkdir_p!(raced_dir)
      precious = Path.join(raced_dir, "user_work.txt")
      File.write!(precious, "precious\n")

      assert {:error, {:unreviewed_edits, "preexisting-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, raced_dir},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn -> %{clean_context | buffers: [late_buf]} end
               )

      assert File.dir?(raced_dir)
      assert File.read!(precious) == "precious\n"

      # Case 2: Target directory was created by this call and .git published,
      # then an unrelated file appeared in it before commit_created_target's final check refused.
      nonempty_new_dir = Path.join(dir, "concurrent-file-dir")
      concurrent_file = Path.join(nonempty_new_dir, "unrelated.txt")
      calls = :atomics.new(1, [])

      assert {:error, {:unreviewed_edits, "preexisting-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, nonempty_new_dir},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn ->
                   case :atomics.add_get(calls, 1, 1) do
                     1 ->
                       clean_context

                     _ ->
                       File.write!(concurrent_file, "do not delete\n")
                       %{clean_context | buffers: [late_buf]}
                   end
                 end
               )

      assert File.dir?(nonempty_new_dir)
      assert File.read!(concurrent_file) == "do not delete\n"
    end

    test "never deletes a .git repository that appeared during preparation", %{tmp_dir: dir} do
      session_id = "session-raced-git-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "raced-git-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      late_file = Path.join(canon_source, "late_git.ex")
      File.write!(late_file, "initial\n")
      late_buf = start_supervised!({BufferProcess, file_path: late_file}, id: :raced_git_buf)

      :ok =
        BufferProcess.apply_edit(
          late_buf,
          0,
          0,
          0,
          0,
          "pending ",
          EditSource.minga(session_id, "raced-git-call")
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Another process creates the target directory and its own .git repo during preparation,
      # before the move's second commit check refuses.
      raced_repo = Path.join(dir, "raced-existing-repo")
      raced_git = Path.join(raced_repo, ".git")
      raced_config = Path.join(raced_git, "config")
      calls = :atomics.new(1, [])

      assert {:error, {:unreviewed_edits, "raced-git-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, raced_repo},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn ->
                   case :atomics.add_get(calls, 1, 1) do
                     1 ->
                       File.mkdir_p!(raced_repo)
                       :ok = Minga.Git.System.init_repo(raced_repo)
                       File.write!(raced_config, File.read!(raced_config) <> "\n# user repo\n")
                       clean_context

                     _ ->
                       %{clean_context | buffers: [late_buf]}
                   end
                 end
               )

      assert File.dir?(raced_git)
      assert File.read!(raced_config) =~ "# user repo"
      assert Path.wildcard(Path.join(dir, ".minga-project-stage-*")) == []
    end

    test "refuses commit when a turn runs and finishes between eligibility check and Session.change_working_folder",
         %{tmp_dir: dir} do
      session_id = "session-stale-fence-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "fence-source")
      target_proj = Path.join(dir, "fence-target")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      session =
        start_session(
          session_id: session_id,
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      assert :ok = Session.subscribe(session)

      assert {:ok, fence} = Session.move_eligibility_fence(session)

      # A turn starts, completes, and finishes before change_working_folder arrives.
      assert :ok = Session.send_prompt(session, "Add a change")
      assert_receive {:agent_event, ^session, {:text_delta, _}}
      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}
      refute Session.active?(session)

      # The stale fence is refused atomically by Session, keeping the conversation in canon_source.
      assert {:error, :stale_move} =
               Session.change_working_folder(session, {:project, canon_target}, fence)

      assert Session.working_folder(session) == {:project, canon_source}

      # Simulate the race inside execute_move_io: turn runs during refresh_review_context.
      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      uncreated_target = Path.join(dir, "fence-new-target")
      calls = :atomics.new(1, [])

      assert {:error, :stale_move} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, uncreated_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn ->
                   if :atomics.add_get(calls, 1, 1) == 2 do
                     :ok = Session.send_prompt(session, "Sneaky turn")
                     assert_receive {:agent_event, ^session, {:text_delta, _}}
                     Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
                     assert_receive {:agent_event, ^session, {:status_changed, :idle}}
                   end

                   clean_context
                 end
               )

      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(uncreated_target)

      # When a turn runs and ALSO leaves a pending edit before Session sees the stale fence,
      # the reconciled error preserves {:unreviewed_edits, label} directly (not double-wrapped)
      # and formats the pending-edits message naming the source project.
      late_fence_file = Path.join(canon_source, "stale_fence_edit.ex")
      File.write!(late_fence_file, "initial\n")

      late_fence_buf =
        start_supervised!({BufferProcess, file_path: late_fence_file}, id: :stale_fence_edit_buf)

      stale_calls = :atomics.new(1, [])

      assert {:error, {:unreviewed_edits, "fence-source"} = reason} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, uncreated_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn ->
                   case :atomics.add_get(stale_calls, 1, 1) do
                     2 ->
                       :ok = Session.send_prompt(session, "Turn leaving edit")
                       assert_receive {:agent_event, ^session, {:text_delta, _}}
                       Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
                       assert_receive {:agent_event, ^session, {:status_changed, :idle}}
                       clean_context

                     3 ->
                       :ok =
                         BufferProcess.apply_edit(
                           late_fence_buf,
                           0,
                           0,
                           0,
                           0,
                           "pending ",
                           EditSource.minga(session_id, "stale-fence-call")
                         )

                       %{clean_context | buffers: [late_fence_buf]}

                     _ ->
                       clean_context
                   end
                 end
               )

      assert ProjectMove.format_error(reason) ==
               "Keep or reject pending changes in fence-source before moving this chat."

      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(uncreated_target)
    end

    test "keeps source in place with no broadcast when before_commit rejects a late edit or a queued turn arrives during commit validation",
         %{tmp_dir: dir} do
      session_id = "session-before-commit-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "before-commit-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      assert :ok = Session.subscribe(session)

      late_file = Path.join(canon_source, "late_before_commit.ex")
      File.write!(late_file, "initial\n")
      late_buf = start_supervised!({BufferProcess, file_path: late_file}, id: :before_commit_buf)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      new_target = Path.join(dir, "before-commit-target")
      calls = :atomics.new(1, [])
      test_pid = self()

      assert {:error, {:unreviewed_edits, "before-commit-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, new_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: fn ->
                   case :atomics.add_get(calls, 1, 1) do
                     # Call 1 (pre-claim) and call 2 (pre-commit) see clean state;
                     # call 3 runs inside Session's before_commit callback while a new turn
                     # arrives in Session's mailbox.
                     3 ->
                       spawn_link(fn ->
                         send(
                           test_pid,
                           {:queued_turn_result,
                            Session.send_prompt(session, "Turn during commit check")}
                         )
                       end)

                       :ok =
                         BufferProcess.apply_edit(
                           late_buf,
                           0,
                           0,
                           0,
                           0,
                           "late ",
                           EditSource.minga(session_id, "before-commit-call")
                         )

                       %{clean_context | buffers: [late_buf]}

                     _ ->
                       clean_context
                   end
                 end
               )

      assert_receive {:queued_turn_result, :ok}
      assert_receive {:agent_event, ^session, {:text_delta, _}}
      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      refute_received {:agent_event, ^session, {:working_folder_changed, _, _}}
      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(new_target)
    end

    test "Session.change_working_folder survives before_commit exceptions and before_commit releases buffer leases",
         %{tmp_dir: dir} do
      session_id = "session-before-commit-safety-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "safety-source")
      target_proj = Path.join(dir, "safety-target")
      swap_dir = Path.join(dir, "safety-swap")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      events = :"project_move_lease_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      # Case 1: Raising, throwing, or exiting inside before_commit leaves Session alive in source.
      assert {:ok, fence} = Session.move_eligibility_fence(session)

      assert {:error, {:before_commit_failed, "boom"}} =
               Session.change_working_folder(
                 session,
                 {:project, canon_target},
                 fence,
                 before_commit: fn -> raise "boom" end
               )

      assert {:error, {:before_commit_failed, {:throw, :boom}}} =
               Session.change_working_folder(
                 session,
                 {:project, canon_target},
                 fence,
                 before_commit: fn -> throw(:boom) end
               )

      assert {:error, {:before_commit_failed, {:exit, :boom}}} =
               Session.change_working_folder(
                 session,
                 {:project, canon_target},
                 fence,
                 before_commit: fn -> exit(:boom) end
               )

      assert Session.working_folder(session) == {:project, canon_source}

      # Case 2: A closed file with pending edits for another task is acquired during before_commit
      # inside a short-lived task, so its lease is released (not pinned to the long-lived Session).
      other_task_file = Path.join(canon_source, "other_task_closed.ex")
      save_closed_minga_edit(other_task_file, "other-session-id", swap_dir, events)
      assert :not_found = Buffer.registered_file_buffer(other_task_file)

      test_pid = self()
      calls = :atomics.new(1, [])

      initial_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: events,
        acquire_opts: [swap_dir: nil]
      }

      swap_context = %{initial_context | acquire_opts: [swap_dir: swap_dir]}

      assert {:ok, ^canon_target, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 review_context: initial_context,
                 refresh_review_context: fn ->
                   if :atomics.add_get(calls, 1, 1) == 2 do
                     send(test_pid, {:before_commit_worker, self()})
                     swap_context
                   else
                     initial_context
                   end
                 end
               )

      assert_receive {:before_commit_worker, worker_pid}
      assert worker_pid != session

      case Buffer.registered_file_buffer(other_task_file) do
        {:ok, leased_buf} ->
          ref = Process.monitor(leased_buf)
          assert_receive {:DOWN, ^ref, :process, ^leased_buf, _reason}
          assert :not_found = Buffer.registered_file_buffer(other_task_file)

        :not_found ->
          :ok
      end

      assert Session.working_folder(session) == {:project, canon_target}
    end

    test "fails closed when persisted swap records are unreadable", %{tmp_dir: dir} do
      session_id = "session-unreadable-swap-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "unreadable-swap-source")
      target_proj = Path.join(dir, "unreadable-swap-target")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      # Case 1: Unreadable / corrupt swap record in swap_dir fails closed for command, tool, and execute.
      corrupt_swap_dir = Path.join(dir, "corrupt-swap")
      File.mkdir_p!(corrupt_swap_dir)
      File.write!(Path.join(corrupt_swap_dir, "corrupt.swap"), "not-a-valid-swap")

      corrupt_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: corrupt_swap_dir]
      }

      assert {:error, {:review_unavailable, "unreadable-swap-source"} = err} =
               ProjectMove.check_open_eligibility(session_id, session, corrupt_context)

      assert ProjectMove.format_error(err) =~ "persisted review state is unreadable"

      assert {:error, {:review_unavailable, "unreadable-swap-source"}} =
               ProjectMove.prepare_move(session_id, session, canon_target, :tool, corrupt_context)

      assert {:error, {:review_unavailable, "unreadable-swap-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 review_context: corrupt_context
               )

      # Case 2: Unreadable swap directory (chmod 0o000) fails closed when enforced by the OS.
      locked_swap_dir = Path.join(dir, "locked-swap")
      File.mkdir_p!(locked_swap_dir)
      File.chmod!(locked_swap_dir, 0o000)
      on_exit(fn -> File.chmod(locked_swap_dir, 0o755) end)

      if File.ls(locked_swap_dir) == {:error, :eacces} do
        locked_context = %{corrupt_context | acquire_opts: [swap_dir: locked_swap_dir]}

        assert {:error, {:review_unavailable, "unreadable-swap-source"}} =
                 ProjectMove.check_open_eligibility(session_id, session, locked_context)

        assert {:error, {:review_unavailable, "unreadable-swap-source"}} =
                 ProjectMove.prepare_move(
                   session_id,
                   session,
                   canon_target,
                   :tool,
                   locked_context
                 )
      end

      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "keeps source in place with no broadcast or persistence when a pending edit arrives during provider restart",
         %{tmp_dir: dir} do
      session_id = "session-restart-edit-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "restart-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      late_file = Path.join(canon_source, "during_restart.ex")
      File.write!(late_file, "initial\n")
      late_buf = start_supervised!({BufferProcess, file_path: late_file}, id: :restart_edit_buf)

      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          # An independent buffer acquires a pending edit while the provider is restarting
          # for the destination, after the first before_commit scan returned :ok.
          :ok =
            BufferProcess.apply_edit(
              late_buf,
              0,
              0,
              0,
              0,
              "restart_edit ",
              EditSource.minga(session_id, "restart-call")
            )
        end
      end

      session =
        start_session(
          session_id: session_id,
          provider: __MODULE__.RestartEditingProvider,
          provider_opts: [
            working_folder: {:project, canon_source},
            project_root: canon_source,
            on_start: on_start
          ]
        )

      assert :ok = Session.subscribe(session)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      new_target = Path.join(dir, "restart-aborted-target")

      assert {:error, {:unreviewed_edits, "restart-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, new_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context
               )

      refute_received {:agent_event, ^session, {:working_folder_changed, _, _}}
      assert Session.working_folder(session) == {:project, canon_source}

      refute Enum.any?(Session.messages(session), fn
               %{content: content} when is_binary(content) ->
                 String.starts_with?(content, "Working folder changed to ")

               _other ->
                 false
             end)

      refute File.exists?(new_target)
    end

    test "corrupt swap record preserves intact pending files for ReviewIndex while failing closed for moves",
         %{tmp_dir: dir} do
      session_id = "session-corrupt-plus-intact-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "corrupt-intact-source")
      target_proj = Path.join(dir, "corrupt-intact-target")
      swap_dir = Path.join(dir, "corrupt-intact-swap")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      File.mkdir_p!(swap_dir)
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      events = :"project_move_corrupt_intact_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})

      intact_file = Path.join(canon_source, "intact_pending.ex")
      save_closed_minga_edit(intact_file, session_id, swap_dir, events)
      File.write!(Path.join(swap_dir, "damaged.swap"), "not-a-valid-swap")

      # Existing callers like ReviewIndex must still retain readable pending files.
      assert Recovery.unreviewed_files(swap_dir: swap_dir, scope: {:project, canon_source}) ==
               [intact_file]

      {:ok, index} =
        ReviewIndex.ensure_started(canon_source,
          events_registry: events,
          swap_opts: [swap_dir: swap_dir]
        )

      on_exit(fn ->
        DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
      end)

      _ = Call.state(index)
      assert intact_file in ReviewIndex.files(canon_source)

      # Move eligibility fails closed on the corrupt swap record.
      assert {:error, :invalid_format} =
               Recovery.unreviewed_files_result(
                 swap_dir: swap_dir,
                 scope: {:project, canon_source}
               )

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: events,
        acquire_opts: [swap_dir: swap_dir]
      }

      assert {:error, {:review_unavailable, "corrupt-intact-source"}} =
               ProjectMove.check_open_eligibility(session_id, session, context)

      assert {:error, {:review_unavailable, "corrupt-intact-source"}} =
               ProjectMove.prepare_move(session_id, session, canon_target, :tool, context)

      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "truncated review frame in a valid swap record fails closed for moves while preserving best-effort callers",
         %{tmp_dir: dir} do
      session_id = "session-trunc-review-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "trunc-review-source")
      other_proj = Path.join(dir, "trunc-review-other")
      target_proj = Path.join(dir, "trunc-review-target")
      swap_dir = Path.join(dir, "trunc-review-swap")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      File.mkdir_p!(Path.join(other_proj, ".git"))
      File.mkdir_p!(Path.join(target_proj, ".git"))
      File.mkdir_p!(swap_dir)
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
      {:ok, canon_other} = Minga.Project.Root.canonical_path(other_proj)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

      events = :"project_move_trunc_review_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events})

      intact_file = Path.join(canon_source, "intact.ex")
      damaged_file = Path.join(canon_source, "damaged_review.ex")
      other_damaged_file = Path.join(canon_other, "other_damaged.ex")

      save_closed_minga_edit(intact_file, session_id, swap_dir, events)
      save_closed_minga_edit(damaged_file, session_id, swap_dir, events)
      save_closed_minga_edit(other_damaged_file, session_id, swap_dir, events)

      # Truncate only the review frame tail of damaged_file and other_damaged_file so
      # Swap.read/1 still returns {:ok, %{review: :invalid, ...}, content}.
      for file <- [damaged_file, other_damaged_file] do
        [swap_path] = Minga.Session.Swap.paths_for_file(file, swap_dir: swap_dir)
        bytes = File.read!(swap_path)
        File.write!(swap_path, binary_part(bytes, 0, byte_size(bytes) - 4))

        assert {:ok, %{path: ^file, review: :invalid}, _content} =
                 Minga.Session.Swap.read(swap_path)
      end

      # Best-effort ReviewIndex callers keep intact files visible.
      assert Recovery.unreviewed_files(swap_dir: swap_dir, scope: {:project, canon_source}) ==
               [intact_file]

      # Strict move inventory fails closed for the damaged source scope, while an out-of-scope
      # damaged review frame does not taint an unrelated clean project.
      assert {:error, :invalid_review} =
               Recovery.unreviewed_files_result(
                 swap_dir: swap_dir,
                 scope: {:project, canon_source}
               )

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: events,
        acquire_opts: [swap_dir: swap_dir]
      }

      assert {:error, {:review_unavailable, "trunc-review-source"}} =
               ProjectMove.check_open_eligibility(session_id, session, context)

      assert {:error, {:review_unavailable, "trunc-review-source"}} =
               ProjectMove.prepare_move(session_id, session, canon_target, :tool, context)

      assert {:error, {:review_unavailable, "trunc-review-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 review_context: context
               )

      assert Session.working_folder(session) == {:project, canon_source}

      # A clean project with no damaged records in its own scope still moves cleanly even when
      # another project's swap record has review: :invalid.
      clean_proj = Path.join(dir, "trunc-review-clean")
      File.mkdir_p!(Path.join(clean_proj, ".git"))
      {:ok, canon_clean} = Minga.Project.Root.canonical_path(clean_proj)

      clean_session =
        start_session(
          session_id: "clean-#{session_id}",
          provider_opts: [working_folder: {:project, canon_clean}, project_root: canon_clean]
        )

      assert {:ok, ^canon_target, false, false} =
               ProjectMove.execute_move_io(
                 clean_session,
                 {:project, canon_clean},
                 {:existing, canon_target},
                 false,
                 session_id: "clean-#{session_id}",
                 review_context: context
               )
    end

    test "keeps target directory intact on Session timeout and reconciles delayed commits vs expired moves",
         %{tmp_dir: dir} do
      session_id = "session-timeout-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "timeout-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Case 1: Caller times out before Session commits; directory and .git stay intact,
      # and the expired deadline prevents Session from executing a queued late call.
      timeout_target = Path.join(dir, "timeout-kept-target")
      test_pid = self()

      timeout_shim =
        spawn_link(fn ->
          timeout_shim_loop(session, test_pid)
        end)

      on_exit(fn -> Process.exit(timeout_shim, :kill) end)

      assert {:error, :move_timed_out} =
               ProjectMove.execute_move_io(
                 timeout_shim,
                 {:project, canon_source},
                 {:create, timeout_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 session_call_opts: [timeout: 20, probe_timeout: 500]
               )

      assert File.dir?(timeout_target)
      assert File.dir?(Path.join(timeout_target, ".git"))

      assert_receive {:deferred_move, new_folder, fence, _deadline_ms}

      assert {:error, :move_timed_out} =
               Session.change_working_folder(
                 session,
                 new_folder,
                 fence,
                 deadline_ms: System.monotonic_time(:millisecond) - 10
               )

      assert Session.working_folder(session) == {:project, canon_source}

      # Case 2: Delayed commit succeeds right after the caller times out; probe reconciles it as {:ok, ...}.
      delayed_target = Path.join(dir, "delayed-commit-target")

      delayed_shim =
        spawn_link(fn ->
          delayed_shim_loop(%{
            folder: {:project, canon_source},
            fence_token: :shim_token
          })
        end)

      on_exit(fn -> Process.exit(delayed_shim, :kill) end)

      assert {:ok, canon_delayed, true, false} =
               ProjectMove.execute_move_io(
                 delayed_shim,
                 {:project, canon_source},
                 {:create, delayed_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 session_call_opts: [timeout: 20, probe_timeout: 500]
               )

      assert File.dir?(canon_delayed)
      assert File.dir?(Path.join(canon_delayed, ".git"))
    end

    test "does not confirm a timed-out or uncertain move when the requested folder is already the source directory",
         %{tmp_dir: dir} do
      session_id = "session-same-dir-#{System.unique_integer([:positive])}"
      real_proj = Path.join(dir, "same-dir-real")
      symlink_proj = Path.join(dir, "same-dir-link")
      store_dir = Path.join(dir, "same-dir-store")
      File.mkdir_p!(Path.join(real_proj, ".git"))
      File.ln_s!(real_proj, symlink_proj)
      {:ok, canon_source} = Minga.Project.Root.canonical_path(real_proj)

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: Minga.Test.SessionMockProvider,
           persist?: true,
           session_store_dir: store_dir,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]},
          id: {:same_dir_session, System.unique_integer([:positive])}
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Case 1: Timed-out move targeting the already-current folder never reports {:ok, ...}
      # even though Session.working_folder already matches canon_source.
      test_pid = self()

      timeout_shim =
        spawn_link(fn ->
          timeout_shim_loop(session, test_pid)
        end)

      on_exit(fn -> Process.exit(timeout_shim, :kill) end)

      assert {:error, :move_timed_out} =
               ProjectMove.execute_move_io(
                 timeout_shim,
                 {:project, canon_source},
                 {:existing, canon_source},
                 false,
                 session_id: session_id,
                 session_store_dir: store_dir,
                 review_context: clean_context,
                 session_call_opts: [timeout: 20, probe_timeout: 500]
               )

      assert_receive {:deferred_move, _new_folder, _fence, _deadline_ms}

      # Case 2: Symlink alias to the same source folder and :unavailable Session whose persisted
      # snapshot already stores canon_source still refuse instead of treating stored == source
      # as proof that an unconfirmed move committed.
      unavailable_shim =
        spawn(fn ->
          unavailable_move_shim({:project, symlink_proj})
        end)

      on_exit(fn ->
        if Process.alive?(unavailable_shim), do: Process.exit(unavailable_shim, :kill)
      end)

      assert {:error, {:uncertain_commit, _}} =
               ProjectMove.execute_move_io(
                 unavailable_shim,
                 {:project, symlink_proj},
                 {:existing, canon_source},
                 false,
                 session_id: session_id,
                 session_store_dir: store_dir,
                 review_context: clean_context,
                 session_call_opts: [timeout: 200, probe_timeout: 200]
               )

      # Case 3: Clean same-directory move validates before_commit (refusing pending edits) and
      # succeeds without persisting or emitting a duplicate working_folder_changed notice.
      pending_file = Path.join(canon_source, "same_dir_pending.ex")
      File.write!(pending_file, "initial\n")
      pending_buf = start_supervised!({BufferProcess, file_path: pending_file}, id: :same_dir_buf)

      :ok =
        BufferProcess.apply_edit(
          pending_buf,
          0,
          0,
          0,
          0,
          "edit ",
          EditSource.minga(session_id, "step-1")
        )

      pending_context = %{clean_context | buffers: [pending_buf]}

      assert {:error, {:unreviewed_edits, "same-dir-real"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_source},
                 false,
                 session_id: session_id,
                 session_store_dir: store_dir,
                 review_context: pending_context
               )

      assert {:ok, review_target, _task, 1} = Buffer.prepare_review(pending_buf, :latest)
      assert {:ok, _} = Buffer.decide_review(pending_buf, review_target, :reject)
      assert :ok = Session.subscribe(session)

      assert {:ok, ^canon_source, false, false} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_source},
                 false,
                 session_id: session_id,
                 session_store_dir: store_dir,
                 review_context: pending_context
               )

      refute_received {:agent_event, ^session, {:working_folder_changed, _, _}}
      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "open and prepared handlers never call Buffer.pending_task_ids synchronously on a busy buffer",
         %{tmp_dir: dir} do
      session_id = "session-nonblocking-editor-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      proto = Path.join(scratch_dir, "proto.ex")
      File.write!(proto, "defmodule Proto do end\n")

      target_dir = Path.join(dir, "nonblocking-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      busy_file = Path.join(dir, "busy.ex")
      File.write!(busy_file, "initial\n")
      busy_buf = start_supervised!({BufferProcess, file_path: busy_file}, id: :busy_move_buf)

      clean_state = attach_session(make_state(dir), session_id, session)

      empty_scratch_dir = Path.join(dir, "nonblocking-empty-scratch")
      File.mkdir_p!(empty_scratch_dir)
      {:ok, canon_empty_scratch} = Minga.Project.Root.canonical_path(empty_scratch_dir)
      empty_session_id = "session-nonblocking-empty-#{System.unique_integer([:positive])}"

      empty_session =
        start_session(
          session_id: empty_session_id,
          provider_opts: [
            working_folder: {:scratch, canon_empty_scratch},
            project_root: canon_empty_scratch
          ]
        )

      prep_confirm_state = ProjectMove.submit_target(clean_state, canon_target)

      assert_receive {:project_move_event,
                      {:prepared, _, ^session_id, ^canon_target, :prompt,
                       {:prompt_scratch_confirm, pending}} = confirm_event}

      prep_ready_state =
        make_state(dir)
        |> attach_session(empty_session_id, empty_session)
        |> ProjectMove.handle_tool_request(empty_session_id, canon_target, false)

      assert_receive {:project_move_event,
                      {:prepared, _, ^empty_session_id, ^canon_target, :tool, {:ready, _, _}} =
                        ready_event}

      :ok = :sys.suspend(busy_buf)

      try do
        buffers = %Buffers{active: nil, list: [busy_buf], active_index: nil}

        state = %{
          prep_confirm_state
          | workspace: SessionState.activate_buffer(prep_confirm_state.workspace, buffers)
        }

        ready_state = %{
          prep_ready_state
          | workspace: SessionState.activate_buffer(prep_ready_state.workspace, buffers)
        }

        refute ProjectMove.unreviewed_edits?(state, session_id)

        # :open_checked opens the prompt without touching busy_buf synchronously.
        after_open =
          ProjectMove.receive_event(
            state,
            {:open_checked, session_id, session, {:ok, scratch}}
          )

        assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
                 after_open.shell_runtime.state.modal

        # :prepared (:prompt_scratch_confirm) opens the y/n prompt without touching busy_buf.
        after_prepared_confirm = ProjectMove.receive_event(state, confirm_event)

        assert {:prompt, %{prompt_ui: %{handler: MoveToProjectConfirm}}} =
                 after_prepared_confirm.shell_runtime.state.modal

        # Confirming y starts the async task without blocking the Editor on busy_buf.
        assert %MingaEditor.State{} = ProjectMove.confirm_scratch_move(state, pending, true)

        # :prepared (:ready) starts the async execute task without blocking on busy_buf.
        assert %MingaEditor.State{} = ProjectMove.receive_event(ready_state, ready_event)
      after
        :ok = :sys.resume(busy_buf)
      end

      assert_receive {:project_move_event, {:moved, _, ^session_id, _, _, _}}
      assert_receive {:project_move_event, {:moved, _, ^empty_session_id, _, _, _}}
    end

    test "surfaces git publication failures instead of committing an uninitialized target as created",
         %{tmp_dir: dir} do
      session_id = "session-git-pub-fail-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "git-pub-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # Case 1: rename fails with :eacces; clean up stage + created dir and report git_init_failed.
      eacces_target = Path.join(dir, "git-eacces-target")

      assert {:error, {:git_init_failed, ^eacces_target, ":eacces"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, eacces_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context,
                 git_rename: fn _src, _dst -> {:error, :eacces} end
               )

      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(eacces_target)
      assert Path.wildcard(Path.join(dir, ".minga-project-stage-*")) == []

      # Case 2: destination already has a non-directory .git file.
      file_git_target = Path.join(dir, "git-file-target")
      File.mkdir_p!(file_git_target)
      File.write!(Path.join(file_git_target, ".git"), "gitdir: /nowhere\n")

      assert {:error, {:git_init_failed, ^file_git_target, msg}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, file_git_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context
               )

      assert msg =~ "not a git repository"
      assert Session.working_folder(session) == {:project, canon_source}
      assert File.regular?(Path.join(file_git_target, ".git"))
      assert Path.wildcard(Path.join(dir, ".minga-project-stage-*")) == []

      # Case 3: destination has an empty .git directory (not an initialized repository).
      empty_git_target = Path.join(dir, "git-empty-dir-target")
      File.mkdir_p!(Path.join(empty_git_target, ".git"))

      assert {:error, {:git_init_failed, ^empty_git_target, msg2}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, empty_git_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context
               )

      assert msg2 =~ "not an initialized git repository"
      assert Session.working_folder(session) == {:project, canon_source}
      assert File.dir?(Path.join(empty_git_target, ".git"))
      assert Path.wildcard(Path.join(dir, ".minga-project-stage-*")) == []
    end

    test "keeps source in place with no snapshot rename or broadcast when an edit becomes pending before_session_snapshot_rename",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "rename-race-store")
      session_id = "session-rename-race-#{System.unique_integer([:positive])}"
      source_proj = Path.join(dir, "rename-race-source")
      File.mkdir_p!(Path.join(source_proj, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)

      assert :ok =
               SessionStore.save(
                 %{
                   id: session_id,
                   model_name: "anthropic/claude-sonnet-4",
                   provider_name: "anthropic",
                   working_folder: {:project, canon_source},
                   messages: [],
                   usage: %MingaAgent.TurnUsage{},
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 store_dir
               )

      late_file = Path.join(canon_source, "rename_race.ex")
      staged_swap_dir = Path.join(dir, "rename-race-staged-swap")
      swap_dir = Path.join(dir, "rename-race-swap")
      File.mkdir_p!(staged_swap_dir)
      File.mkdir_p!(swap_dir)

      save_closed_minga_edit(
        late_file,
        session_id,
        staged_swap_dir,
        Minga.Events.default_registry()
      )

      [swap_filename] = File.ls!(staged_swap_dir)

      new_target = Path.join(dir, "rename-race-target")
      tmp_path = Path.join(SessionStore.sessions_dir(store_dir), "#{session_id}.json.tmp")
      armed = :atomics.new(1, [])

      injector = fn
        :before_session_snapshot_rename ->
          if :atomics.get(armed, 1) == 1 and File.exists?(tmp_path) and
               File.read!(tmp_path) =~ Path.basename(new_target) do
            File.cp!(
              Path.join(staged_swap_dir, swap_filename),
              Path.join(swap_dir, swap_filename)
            )
          end

          :ok

        _other ->
          :ok
      end

      session =
        start_session(
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: injector,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      assert :ok = Session.load_session(session, session_id)
      :atomics.put(armed, 1, 1)
      assert :ok = Session.subscribe(session)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: swap_dir]
      }

      assert {:error, {:unreviewed_edits, "rename-race-source"}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, new_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context
               )

      refute_received {:agent_event, ^session, {:working_folder_changed, _, _}}
      assert Session.working_folder(session) == {:project, canon_source}
      refute File.exists?(new_target)
      refute File.exists?(tmp_path)
      assert {:ok, loaded} = SessionStore.load(session_id, store_dir)
      assert loaded.stored_working_folder == WorkingFolder.stored({:project, canon_source})
    end

    test "retains destination and allows reopening conversation after :snapshot_commit_uncertain failure",
         %{tmp_dir: dir} do
      # Case A: after-rename sync fails, disk verification succeeds -> reconciles to new folder & reopens writable.
      store_a = Path.join(dir, "uncertain-save-store-a")
      id_a = "session-uncertain-a-#{System.unique_integer([:positive])}"
      source_a = Path.join(dir, "uncertain-source-a")
      target_a = Path.join(dir, "uncertain-target-a")
      File.mkdir_p!(Path.join(source_a, ".git"))
      {:ok, canon_source_a} = Minga.Project.Root.canonical_path(source_a)

      assert :ok =
               SessionStore.save(
                 %{
                   id: id_a,
                   model_name: "anthropic/claude-sonnet-4",
                   provider_name: "anthropic",
                   working_folder: {:project, canon_source_a},
                   messages: [],
                   usage: %MingaAgent.TurnUsage{},
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 store_a
               )

      armed_a = :atomics.new(1, [])

      injector_a = fn
        :after_session_snapshot_rename ->
          if :atomics.get(armed_a, 1) == 1, do: {:error, :sync_failed}, else: :ok

        _other ->
          :ok
      end

      session_a =
        start_session(
          persist?: true,
          session_store_dir: store_a,
          session_store_fault_injector: injector_a,
          provider_opts: [
            working_folder: {:project, canon_source_a},
            project_root: canon_source_a
          ]
        )

      assert :ok = Session.load_session(session_a, id_a)
      :atomics.put(armed_a, 1, 1)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      assert {:ok, canon_target_a, true, false} =
               ProjectMove.execute_move_io(
                 session_a,
                 {:project, canon_source_a},
                 {:create, target_a},
                 false,
                 session_id: id_a,
                 review_context: clean_context
               )

      assert File.dir?(canon_target_a)
      assert File.dir?(Path.join(canon_target_a, ".git"))
      stop_and_wait(session_a)

      reopened_a =
        start_session(
          persist?: true,
          session_store_dir: store_a,
          provider_opts: [
            working_folder: {:project, canon_target_a},
            project_root: canon_target_a
          ]
        )

      assert :ok = Session.load_session(reopened_a, id_a)
      assert Session.working_folder(reopened_a) == {:project, canon_target_a}
      refute WorkingFolder.read_only?(Session.working_folder(reopened_a))

      # Case B: after-rename sync AND recovery sync both fail -> returns uncertain error,
      # retains target directory + .git intact, and reopening once readable keeps the moved folder writable.
      store_b = Path.join(dir, "uncertain-save-store-b")
      id_b = "session-uncertain-b-#{System.unique_integer([:positive])}"
      source_b = Path.join(dir, "uncertain-source-b")
      target_b = Path.join(dir, "uncertain-target-b")
      File.mkdir_p!(Path.join(source_b, ".git"))
      {:ok, canon_source_b} = Minga.Project.Root.canonical_path(source_b)

      assert :ok =
               SessionStore.save(
                 %{
                   id: id_b,
                   model_name: "anthropic/claude-sonnet-4",
                   provider_name: "anthropic",
                   working_folder: {:project, canon_source_b},
                   messages: [],
                   usage: %MingaAgent.TurnUsage{},
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 store_b
               )

      armed_b = :atomics.new(1, [])

      injector_b = fn
        :after_session_snapshot_rename ->
          if :atomics.get(armed_b, 1) == 1 do
            :atomics.put(armed_b, 1, 2)
            {:error, :sync_failed}
          else
            :ok
          end

        :before_session_snapshot_recovery_sync ->
          if :atomics.get(armed_b, 1) == 2, do: {:error, :recovery_sync_failed}, else: :ok

        _other ->
          :ok
      end

      session_b =
        start_session(
          persist?: true,
          session_store_dir: store_b,
          session_store_fault_injector: injector_b,
          provider_opts: [
            working_folder: {:project, canon_source_b},
            project_root: canon_source_b
          ]
        )

      assert :ok = Session.load_session(session_b, id_b)
      :atomics.put(armed_b, 1, 1)

      assert {:error, {:snapshot_commit_uncertain, :sync_failed} = err} =
               ProjectMove.execute_move_io(
                 session_b,
                 {:project, canon_source_b},
                 {:create, target_b},
                 false,
                 session_id: id_b,
                 review_context: clean_context
               )

      assert ProjectMove.format_error(err) =~ "Kept the destination directory intact"
      {:ok, canon_target_b} = Minga.Project.Root.canonical_path(target_b)
      assert File.dir?(canon_target_b)
      assert File.dir?(Path.join(canon_target_b, ".git"))
      stop_and_wait(session_b)

      reopened_b =
        start_session(
          persist?: true,
          session_store_dir: store_b,
          provider_opts: [
            working_folder: {:project, canon_target_b},
            project_root: canon_target_b
          ]
        )

      assert :ok = Session.load_session(reopened_b, id_b)
      assert Session.working_folder(reopened_b) == {:project, canon_target_b}
      refute WorkingFolder.read_only?(Session.working_folder(reopened_b))
    end

    test "reconciles :snapshot_commit_uncertain cleanly when Session.working_folder starts as nil",
         %{tmp_dir: dir} do
      store_dir = Path.join(dir, "uncertain-nil-folder-store")
      source = Path.join(dir, "uncertain-nil-source")
      target = Path.join(dir, "uncertain-nil-target")
      File.mkdir_p!(Path.join(source, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)

      armed = :atomics.new(1, [])

      injector = fn
        :after_session_snapshot_rename ->
          if :atomics.get(armed, 1) == 1, do: {:error, :sync_failed}, else: :ok

        _other ->
          :ok
      end

      session =
        start_session(
          persist?: true,
          session_store_dir: store_dir,
          session_store_fault_injector: injector,
          provider_opts: [
            working_folder: {:project, canon_source},
            project_root: canon_source
          ]
        )

      # Before any turn or load_session, internal state.working_folder is nil while
      # Session.working_folder/1 falls back to provider.opts[:working_folder].
      assert :sys.get_state(session).working_folder == nil
      assert Session.working_folder(session) == {:project, canon_source}

      :atomics.put(armed, 1, 1)

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      assert {:ok, canon_target, true, false} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:create, target},
                 false,
                 session_id: Session.session_id(session),
                 review_context: clean_context
               )

      assert Session.working_folder(session) == {:project, canon_target}
      assert File.dir?(canon_target)
      assert File.dir?(Path.join(canon_target, ".git"))
    end

    test "retains newly published target and .git when another chat adopts it concurrently before first move is refused",
         %{tmp_dir: dir} do
      source_a = Path.join(dir, "overlap-source-a")
      source_b = Path.join(dir, "overlap-source-b")
      target = Path.join(dir, "overlap-created-target")
      File.mkdir_p!(Path.join(source_a, ".git"))
      File.mkdir_p!(Path.join(source_b, ".git"))
      {:ok, canon_source_a} = Minga.Project.Root.canonical_path(source_a)
      {:ok, canon_source_b} = Minga.Project.Root.canonical_path(source_b)

      id_a = "overlap-a-#{System.unique_integer([:positive])}"
      id_b = "overlap-b-#{System.unique_integer([:positive])}"
      test_pid = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(test_pid, {:overlap_provider_restarting, self()})

          receive do
            :proceed_restart -> :ok
          end
        end
      end

      session_a =
        start_session(
          session_id: id_a,
          provider: __MODULE__.RestartEditingProvider,
          provider_opts: [
            working_folder: {:project, canon_source_a},
            project_root: canon_source_a,
            on_start: on_start
          ]
        )

      session_b =
        start_session(
          session_id: id_b,
          provider_opts: [
            working_folder: {:project, canon_source_b},
            project_root: canon_source_b
          ]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      move_a_task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session_a,
            {:project, canon_source_a},
            {:create, target},
            false,
            session_id: id_a,
            review_context: clean_context
          )
        end)

      assert_receive {:overlap_provider_restarting, gate_pid}
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      assert File.dir?(canon_target)
      assert File.dir?(Path.join(canon_target, ".git"))

      # Concurrent second chat adopts the published target via {:existing, canon_target} and succeeds.
      assert {:ok, ^canon_target, false, false} =
               ProjectMove.execute_move_io(
                 session_b,
                 {:project, canon_source_b},
                 {:existing, canon_target},
                 false,
                 session_id: id_b,
                 review_context: clean_context
               )

      assert Session.working_folder(session_b) == {:project, canon_target}

      # An edit becomes pending in source_a before session_a finishes committing, so move A is vetoed.
      edited_path = Path.join(canon_source_a, "late_overlap_edit.ex")
      File.write!(edited_path, "defmodule LateOverlap do end\n")

      {:ok, buf} =
        start_supervised(
          {BufferProcess, file_path: edited_path, swap_dir: Path.join(dir, "overlap-swap")}
        )

      assert :ok =
               BufferProcess.apply_edit(
                 buf,
                 0,
                 0,
                 0,
                 0,
                 "# pending\n",
                 EditSource.minga(id_a, "step-1")
               )

      send(gate_pid, :proceed_restart)

      assert {:error, {:unreviewed_edits, label}} = Task.await(move_a_task)
      assert label == Path.basename(canon_source_a)
      assert Session.working_folder(session_a) == {:project, canon_source_a}
      assert Session.working_folder(session_b) == {:project, canon_target}
      assert File.dir?(canon_target)
      assert File.dir?(Path.join(canon_target, ".git"))
    end

    test "refuses commit when a slow before_commit scan finishes after the move deadline expires",
         %{tmp_dir: dir} do
      session_id = "session-slow-deadline-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "slow-deadline-source")
      target = Path.join(dir, "slow-deadline-target")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      {:ok, fence} = Session.move_eligibility_fence(session)
      calls = :atomics.new(1, [])

      slow_before_commit = fn ->
        :atomics.add(calls, 1, 1)

        receive do
        after
          40 -> :ok
        end
      end

      assert {:error, :move_timed_out} =
               Session.change_working_folder(session, {:project, canon_target}, fence,
                 timeout: 5_000,
                 deadline_ms: System.monotonic_time(:millisecond) + 15,
                 before_commit: slow_before_commit
               )

      assert :atomics.get(calls, 1) >= 1
      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "refuses move when an edit arrives in an already-scanned open buffer mid-scan",
         %{tmp_dir: dir} do
      session_id = "session-mid-scan-edit-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "mid-scan-source")
      target = Path.join(dir, "mid-scan-target")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      first_path = Path.join(canon_source, "first.ex")
      second_path = Path.join(canon_source, "second.ex")
      File.write!(first_path, "defmodule First do end\n")

      {:ok, buf_1} =
        start_supervised(
          {BufferProcess, file_path: first_path, swap_dir: Path.join(dir, "swap1")}
        )

      test_pid = self()
      armed = :atomics.new(1, [])
      :atomics.put(armed, 1, 1)

      buf_2 =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(Minga.Buffer.Registry, second_path, nil)
             send(test_pid, {:buf2_ready, self()})
             mid_scan_shim_loop(armed, test_pid)
           end},
          id: {:mid_scan_buf2, System.unique_integer([:positive])}
        )

      assert_receive {:buf2_ready, ^buf_2}

      task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            {:project, canon_source},
            {:existing, canon_target},
            false,
            session_id: session_id,
            review_context: %{
              displayed_pending?: false,
              buffers: [buf_1, buf_2],
              events_registry: Minga.Events.default_registry(),
              acquire_opts: [swap_dir: nil]
            }
          )
        end)

      assert_receive {:scanning_second_buffer, ^buf_2}

      # Edit buf_1 AFTER Pass 1 already scanned buf_1 as clean, while Pass 1 is waiting on buf_2.
      assert :ok =
               BufferProcess.apply_edit(
                 buf_1,
                 0,
                 0,
                 0,
                 0,
                 "# late mid-scan edit\n",
                 EditSource.minga(session_id, "step-1")
               )

      send(buf_2, :proceed_second_buffer)

      assert {:error, {:unreviewed_edits, "mid-scan-source"}} = Task.await(task)
      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "refuses existing-destination move when MoveCoordinator cannot issue a claim", %{
      tmp_dir: dir
    } do
      session_id = "session-coord-unavail-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "coord-unavail-source")
      target = Path.join(dir, "coord-unavail-target")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]
        )

      assert {:error, {:coordinator_unavailable, ^canon_target}} =
               ProjectMove.execute_move_io(
                 session,
                 {:project, canon_source},
                 {:existing, canon_target},
                 false,
                 session_id: session_id,
                 move_coordinator: :missing_move_coordinator_for_test,
                 review_context: %{
                   displayed_pending?: false,
                   buffers: [],
                   events_registry: Minga.Events.default_registry(),
                   acquire_opts: [swap_dir: nil]
                 }
               )

      assert Session.working_folder(session) == {:project, canon_source}
    end

    test "pins created claim to granting coordinator instance and retains destination on restart between publication and registration",
         %{tmp_dir: dir} do
      coord_name = :"move_coord_restart_#{System.unique_integer([:positive])}"
      {:ok, coord_1} = Minga.Project.MoveCoordinator.start_link(name: coord_name)

      id_a = "session-coord-restart-a-#{System.unique_integer([:positive])}"
      id_b = "session-coord-restart-b-#{System.unique_integer([:positive])}"
      source_a = Path.join(dir, "coord-restart-src-a")
      source_b = Path.join(dir, "coord-restart-src-b")
      target = Path.join(dir, "coord-restart-dest")
      File.mkdir_p!(Path.join(source_a, ".git"))
      File.mkdir_p!(Path.join(source_b, ".git"))
      {:ok, canon_source_a} = Minga.Project.Root.canonical_path(source_a)
      {:ok, canon_source_b} = Minga.Project.Root.canonical_path(source_b)

      session_a =
        start_session(
          session_id: id_a,
          provider_opts: [
            working_folder: {:project, canon_source_a},
            project_root: canon_source_a
          ]
        )

      session_b =
        start_session(
          session_id: id_b,
          provider_opts: [
            working_folder: {:project, canon_source_b},
            project_root: canon_source_b
          ]
        )

      edited_a = Path.join(canon_source_a, "pending_after_restart.ex")
      File.write!(edited_a, "defmodule PendingRestart do end\n")

      {:ok, buf_a} =
        start_supervised({BufferProcess, file_path: edited_a, swap_dir: Path.join(dir, "swap-r")})

      test_pid = self()

      ref_fn = fn staged_git, dest_git ->
        :ok = File.rename(staged_git, dest_git)
        # Simulate MoveCoordinator restarting between publication and record_created_claim.
        :ok = GenServer.stop(coord_1, :normal)
        {:ok, coord_2} = Minga.Project.MoveCoordinator.start_link(name: coord_name)
        send(test_pid, {:restarted_coordinator, coord_2})

        receive do
          :proceed_after_restart -> :ok
        end
      end

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      move_a_task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session_a,
            {:project, canon_source_a},
            {:create, target},
            false,
            session_id: id_a,
            move_coordinator: coord_name,
            git_rename: ref_fn,
            refresh_review_context: fn ->
              {:ok, %{clean_context | buffers: [buf_a]}}
            end,
            review_context: clean_context
          )
        end)

      assert_receive {:restarted_coordinator, coord_2}
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)

      # Second chat adopts the published target on replacement coordinator coord_2.
      assert {:ok, ^canon_target, false, false} =
               ProjectMove.execute_move_io(
                 session_b,
                 {:project, canon_source_b},
                 {:existing, canon_target},
                 false,
                 session_id: id_b,
                 move_coordinator: coord_name,
                 review_context: clean_context
               )

      assert Session.working_folder(session_b) == {:project, canon_target}

      # Now add a pending edit for session_a and let move A try to register its claim and validate.
      assert :ok =
               BufferProcess.apply_edit(
                 buf_a,
                 0,
                 0,
                 0,
                 0,
                 "# unreviewed\n",
                 EditSource.minga(id_a, "step-1")
               )

      send(move_a_task.pid, :proceed_after_restart)

      assert {:error, {:unreviewed_edits, "coord-restart-src-a"}} = Task.await(move_a_task)
      assert Session.working_folder(session_a) == {:project, canon_source_a}
      assert Session.working_folder(session_b) == {:project, canon_target}
      assert File.dir?(canon_target)
      assert File.dir?(Path.join(canon_target, ".git"))

      if Process.alive?(coord_2), do: GenServer.stop(coord_2)
    end

    test "blocks concurrent task-attributed public buffer edits during the final before_rename scan immediately before saving",
         %{tmp_dir: dir} do
      session_id = "session-final-pass-fence-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "final-pass-source")
      target = Path.join(dir, "final-pass-target")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      store_dir = Path.join(dir, "final-pass-store")

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: Minga.Test.SessionMockProvider,
           persist?: true,
           session_store_dir: store_dir,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]},
          id: {:final_pass_session, System.unique_integer([:positive])}
        )

      first_path = Path.join(canon_source, "first_final.ex")
      second_path = Path.join(canon_source, "second_final.ex")
      File.write!(first_path, "defmodule FirstFinal do end\n")

      {:ok, buf_1} =
        start_supervised(
          {BufferProcess, file_path: first_path, swap_dir: Path.join(dir, "final-swap")}
        )

      test_pid = self()
      armed = :atomics.new(1, [])

      buf_2 =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(Minga.Buffer.Registry, second_path, nil)
             send(test_pid, {:final_buf2_ready, self()})
             mid_scan_shim_loop(armed, test_pid)
           end},
          id: {:final_buf2, System.unique_integer([:positive])}
        )

      assert_receive {:final_buf2_ready, ^buf_2}

      final_context = %{
        displayed_pending?: false,
        buffers: [buf_1, buf_2],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            {:project, canon_source},
            {:existing, canon_target},
            false,
            session_id: session_id,
            refresh_review_context: fn ->
              tmp_written? =
                case File.ls(SessionStore.sessions_dir(store_dir)) do
                  {:ok, entries} -> Enum.any?(entries, &String.ends_with?(&1, ".tmp"))
                  _ -> false
                end

              if tmp_written?, do: :atomics.put(armed, 1, 1)
              {:ok, final_context}
            end,
            review_context: final_context,
            session_call_opts: [
              before_commit_timeout: 5_000,
              timeout: 5_000
            ]
          )
        end)

      assert_receive {:scanning_second_buffer, ^buf_2}

      # While the final before_rename pass already scanned buf_1 as clean and is waiting on buf_2,
      # a concurrent task-attributed public edit on buf_1 is blocked by CancellationGate's task halt.
      assert {:error, :stopped} =
               BufferProcess.apply_edit(
                 buf_1,
                 0,
                 0,
                 0,
                 0,
                 "# late final edit\n",
                 EditSource.minga(session_id, "step-1")
               )

      assert {:error, :stopped} =
               BufferProcess.replace_lines(
                 buf_1,
                 0,
                 0,
                 "# line edit\n",
                 EditSource.minga(session_id, "step-2")
               )

      assert {:error, :stopped} =
               BufferProcess.find_and_replace(
                 buf_1,
                 "FirstFinal",
                 "Blocked",
                 EditSource.minga(session_id, "step-3")
               )

      assert {:error, :stopped} =
               BufferProcess.replace_content(
                 buf_1,
                 "# replaced content\n",
                 EditSource.minga(session_id, "step-4")
               )

      send(buf_2, :proceed_second_buffer)

      assert {:ok, ^canon_target, false, false} = Task.await(task)
      assert Session.working_folder(session) == {:project, canon_target}
      assert Minga.Buffer.TaskReject.scope({:minga, session_id}, [buf_1], []).changes == 0
    end

    test "blocks Buffer.restore_review for the moving task during the final before_rename scan while waiting on another buffer",
         %{tmp_dir: dir} do
      session_id = "session-restore-fence-#{System.unique_integer([:positive])}"
      source = Path.join(dir, "restore-fence-source")
      target = Path.join(dir, "restore-fence-target")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(target, ".git"))
      {:ok, canon_source} = Minga.Project.Root.canonical_path(source)
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target)
      store_dir = Path.join(dir, "restore-fence-store")

      session =
        start_supervised!(
          {Session,
           session_id: session_id,
           provider: Minga.Test.SessionMockProvider,
           persist?: true,
           session_store_dir: store_dir,
           model_name: "anthropic/claude-sonnet-4",
           credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
           provider_opts: [working_folder: {:project, canon_source}, project_root: canon_source]},
          id: {:restore_fence_session, System.unique_integer([:positive])}
        )

      first_path = Path.join(canon_source, "restorable.ex")
      second_path = Path.join(canon_source, "second_restore.ex")
      File.write!(first_path, "defmodule Restorable do end\n")

      {:ok, buf_1} =
        start_supervised(
          {BufferProcess, file_path: first_path, swap_dir: Path.join(dir, "restore-swap")}
        )

      # Apply and reject a unit for session_id so buf_1 is clean but holds a restorable receipt.
      assert :ok =
               BufferProcess.apply_edit(
                 buf_1,
                 0,
                 0,
                 0,
                 0,
                 "# pending edit\n",
                 EditSource.minga(session_id, "step-1")
               )

      assert {:ok, review_target, _task, 1} = Buffer.prepare_review(buf_1, :latest)
      assert {:ok, [receipt]} = Buffer.decide_review(buf_1, review_target, :reject)
      assert Minga.Buffer.TaskReject.scope({:minga, session_id}, [buf_1], []).changes == 0

      test_pid = self()
      armed = :atomics.new(1, [])

      buf_2 =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} = Registry.register(Minga.Buffer.Registry, second_path, nil)
             send(test_pid, {:restore_buf2_ready, self()})
             mid_scan_shim_loop(armed, test_pid)
           end},
          id: {:restore_buf2, System.unique_integer([:positive])}
        )

      assert_receive {:restore_buf2_ready, ^buf_2}

      final_context = %{
        displayed_pending?: false,
        buffers: [buf_1, buf_2],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      task =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            {:project, canon_source},
            {:existing, canon_target},
            false,
            session_id: session_id,
            refresh_review_context: fn ->
              tmp_written? =
                case File.ls(SessionStore.sessions_dir(store_dir)) do
                  {:ok, entries} -> Enum.any?(entries, &String.ends_with?(&1, ".tmp"))
                  _ -> false
                end

              if tmp_written?, do: :atomics.put(armed, 1, 1)
              {:ok, final_context}
            end,
            review_context: final_context,
            session_call_opts: [
              before_commit_timeout: 5_000,
              timeout: 5_000
            ]
          )
        end)

      assert_receive {:scanning_second_buffer, ^buf_2}

      # While before_rename already scanned buf_1 as clean and waits on buf_2, restoring the
      # rejected unit for session_id is blocked by the move halt before publishing anything.
      assert {:error, :stopped} = Buffer.restore_review(buf_1, receipt)
      assert Minga.Buffer.TaskReject.scope({:minga, session_id}, [buf_1], []).changes == 0

      send(buf_2, :proceed_second_buffer)

      assert {:ok, ^canon_target, false, false} = Task.await(task)
      assert Session.working_folder(session) == {:project, canon_target}
      assert Minga.Buffer.TaskReject.scope({:minga, session_id}, [buf_1], []).changes == 0

      # Once the move halt releases, restore_review works again.
      assert :ok = Buffer.restore_review(buf_1, receipt)
      assert Minga.Buffer.TaskReject.scope({:minga, session_id}, [buf_1], []).changes == 1
    end
  end

  defp mid_scan_shim_loop(armed, test_pid) do
    receive do
      {:"$gen_call", from, {:prepare_task_reject, _task, _candidate}} ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          send(test_pid, {:scanning_second_buffer, self()})

          receive do
            :proceed_second_buffer -> :ok
          end
        end

        GenServer.reply(from, :empty)
        mid_scan_shim_loop(armed, test_pid)

      {:"$gen_call", from, :pending_task_ids} ->
        GenServer.reply(from, [])
        mid_scan_shim_loop(armed, test_pid)
    end
  end

  defp overlap_held_buf_loop(hold_scan, test_pid, held_from) do
    receive do
      {:"$gen_call", from, {:prepare_task_reject, _task, _candidate}} ->
        if :atomics.get(hold_scan, 1) == 1 and is_nil(held_from) do
          :atomics.put(hold_scan, 1, 0)
          send(test_pid, {:overlap_staging_held, self()})
          overlap_held_buf_loop(hold_scan, test_pid, from)
        else
          GenServer.reply(from, :empty)
          overlap_held_buf_loop(hold_scan, test_pid, held_from)
        end

      {:"$gen_call", from, :pending_task_ids} ->
        GenServer.reply(from, [])
        overlap_held_buf_loop(hold_scan, test_pid, held_from)

      {:"$gen_call", from, :cursor} ->
        GenServer.reply(from, {0, 0})
        overlap_held_buf_loop(hold_scan, test_pid, held_from)

      :proceed_overlap_staging when is_tuple(held_from) ->
        GenServer.reply(held_from, :empty)
        overlap_held_buf_loop(hold_scan, test_pid, nil)
    end
  end

  defp timeout_shim_loop(session, test_pid) do
    receive do
      {:"$gen_call", from, :move_eligibility_fence} ->
        GenServer.reply(from, Session.move_eligibility_fence(session))
        timeout_shim_loop(session, test_pid)

      {:"$gen_call", from, :working_folder} ->
        GenServer.reply(from, Session.working_folder(session))
        timeout_shim_loop(session, test_pid)

      {:"$gen_call", from, {:working_folder_snapshot, _commit_token}} ->
        GenServer.reply(
          from,
          {Session.working_folder(session), Session.move_commit_seq(session), :not_committed}
        )

        timeout_shim_loop(session, test_pid)

      {:"$gen_call", _from,
       {:change_working_folder, new_folder, fence, deadline_ms, _before, _receipt_spec}} ->
        send(test_pid, {:deferred_move, new_folder, fence, deadline_ms})
        timeout_shim_loop(session, test_pid)
    end
  end

  defp interleaved_timeout_shim_loop(state) do
    receive do
      {:"$gen_call", from, :move_eligibility_fence} ->
        GenServer.reply(from, {:ok, {state.folder, state.fence_token}})
        interleaved_timeout_shim_loop(state)

      {:"$gen_call", from, {:working_folder_snapshot, _commit_token}} ->
        GenServer.reply(
          from,
          {state.interleaved_folder, state.interleaved_seq, :not_committed}
        )

        interleaved_timeout_shim_loop(state)

      {:"$gen_call", _from,
       {:change_working_folder, _new_folder, _fence, _deadline, before, _receipt_spec}} ->
        :ok = before.()
        interleaved_timeout_shim_loop(state)
    end
  end

  defp delayed_shim_loop(%{folder: folder, fence_token: token} = state) do
    receipts = Map.get(state, :receipts, %{})

    receive do
      {:"$gen_call", from, :move_eligibility_fence} ->
        GenServer.reply(from, {:ok, {folder, token}})
        delayed_shim_loop(state)

      {:"$gen_call", from, :working_folder} ->
        GenServer.reply(from, folder)
        delayed_shim_loop(state)

      {:"$gen_call", from, {:working_folder_snapshot, commit_token}} ->
        GenServer.reply(from, {folder, 1, Map.get(receipts, commit_token, :not_committed)})
        delayed_shim_loop(state)

      {:"$gen_call", from, {:refresh_working_folder_prefix, _expected_folder}} ->
        GenServer.reply(from, :ok)
        delayed_shim_loop(state)

      {:"$gen_call", _from,
       {:change_working_folder, new_folder, _fence, _deadline, before, {:receipt, commit_token}}} ->
        :ok = before.()
        # Simulate Session committing the move slightly after the caller's call timeout expires.
        state
        |> Map.put(:folder, new_folder)
        |> Map.put(:receipts, Map.put(receipts, commit_token, {:committed, 1}))
        |> delayed_shim_loop()
    end
  end

  defp unavailable_move_shim(folder) do
    receive do
      {:"$gen_call", from, :move_eligibility_fence} ->
        GenServer.reply(from, {:ok, {folder, :shim_token}})
        unavailable_move_shim(folder)

      {:"$gen_call", _from,
       {:change_working_folder, _folder, _fence, _deadline, _before, _receipt_spec}} ->
        Process.exit(self(), :shutdown)
    end
  end

  defp save_closed_minga_edit(path, session_id, swap_dir, events) do
    File.write!(path, "before\n")

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, swap_dir: swap_dir, events_registry: events},
        id: make_ref(),
        restart: :temporary
      )

    :ok =
      BufferProcess.apply_edit(
        buffer,
        0,
        0,
        0,
        0,
        "edited ",
        EditSource.minga(session_id, "step-1")
      )

    :ok = Buffer.save(buffer)
    :ok = GenServer.stop(buffer)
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

  describe "stale move binding guards and hardened scratch transfer" do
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

      assert ProjectMove.pending_tool_moves(state) == %{session_id => binding}

      # Once the active turn finishes, the requeued creation binding succeeds cleanly.
      :sys.replace_state(session, fn s ->
        %{s | turn_execution: MingaAgent.Session.TurnExecution.reset(s.turn_execution)}
      end)

      moved =
        state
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

    test "stale :session_busy reply from bound execute preserves MoveBinding when requeued", %{
      tmp_dir: dir
    } do
      session_id = "session-busy-exec-requeue-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      target = Path.join(dir, "busy-exec-requeue-target")
      {:ok, binding} = MoveBinding.pin(target)
      canon_target = binding.canonical_path

      {ref, _epoch, state} =
        make_state(dir)
        |> attach_session(session_id, session)
        |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))
        |> EditorState.ensure_project_move_attempt(session_id)

      attempt = %{
        ref: ref,
        session: session,
        idle_gen: 0,
        attempt_epoch: 0,
        move_binding: binding
      }

      requeued =
        ProjectMove.receive_event(
          state,
          {:moved, attempt, session_id, canon_target, :tool, {:error, :session_busy}}
        )

      assert ProjectMove.pending_tool_moves(requeued) == %{session_id => binding}

      moved =
        requeued
        |> Conversations.update(session_id, &Conversation.set_status(&1, :idle))
        |> ProjectMove.run_pending_if_idle(session, :idle)
        |> await_event()
        |> await_event()

      assert Session.working_folder(session) == {:project, canon_target}
      assert ProjectMove.pending_tool_moves(moved) == %{}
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
          provider: PostCommitHookProvider,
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

      assert {:error, {:before_commit_failed, "boom"}} =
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

      assert {:error, {:before_commit_failed, :wat}} =
               Session.change_working_folder(
                 session,
                 WorkingFolder.at(canon_target),
                 before_commit: fn -> :wat end
               )

      assert Process.alive?(session)
      assert Session.working_folder(session) == scratch
      provider_after = Session.get_provider(session)
      assert is_pid(provider_after) and Process.alive?(provider_after)
      assert :sys.get_state(session).provider.opts[:project_root] == scratch_dir
      assert {:error, :enoent} = SessionStore.load(session_id, store_dir)
      refute_receive {:agent_event, ^session, {:working_folder_changed, _, _}}
    end

    test "refuses bound move of an empty scratch conversation to a symlink alias of its own scratch directory without deleting it",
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

      assert File.dir?(scratch_dir)
      assert Session.working_folder(session) == scratch
    end

    test "Session GenServer adopting a new conversation mid-move rejects stale bound move before mutation",
         %{tmp_dir: dir} do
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

    test "scratch transfer rejects unreadable scratch directories, detects late unlisted entries, and preserves 0o7777 sticky modes",
         %{tmp_dir: dir} do
      # Case 1: Late-appearing file in scratch_dir during publish is rejected before deleting sources.
      {:scratch, scratch_a} =
        WorkingFolder.scratch("late-unlisted-src-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf(scratch_a) end)
      dest_a = Path.join(dir, "late-unlisted-dest")
      File.mkdir_p!(dest_a)
      File.write!(Path.join(scratch_a, "first.txt"), "frozen entry")

      spawn_late_file = fn staged_file, dst ->
        with :ok <- File.ln(staged_file, dst) do
          File.write!(Path.join(scratch_a, "late-comer.txt"), "appeared after prestage")
        end
      end

      assert {:error, {:incomplete_transfer, ^dest_a, preserved}} =
               ProjectMove.move_scratch_files(scratch_a, dest_a, link_fn: spawn_late_file)

      assert preserved == [Path.join(scratch_a, "first.txt")]
      assert File.read!(Path.join(scratch_a, "first.txt")) == "frozen entry"
      assert File.read!(Path.join(scratch_a, "late-comer.txt")) == "appeared after prestage"

      # Case 2: Unreadable scratch_dir surfaces {:file_move_failed, dir, :eacces}.
      scratch_c = Path.join(dir, "frozen-unreadable-src")
      dest_c = Path.join(dir, "frozen-unreadable-dest")
      File.mkdir_p!(scratch_c)
      File.mkdir_p!(dest_c)

      on_exit(fn -> _ = File.chmod(scratch_c, 0o700) end)
      File.chmod!(scratch_c, 0o000)

      if match?({:error, :eacces}, File.ls(scratch_c)) do
        assert {:error, {:file_move_failed, ^scratch_c, :eacces}} =
                 ProjectMove.move_scratch_files(scratch_c, dest_c)
      end

      # Case 3: Preserves non-default file/directory modes and 0o1770 sticky bits across atomic staging.
      {:scratch, scratch_sticky} =
        WorkingFolder.scratch("sticky-mode-src-#{System.unique_integer([:positive])}")

      dest_sticky = Path.join(dir, "sticky-mode-dst")
      sub_dir = Path.join(scratch_sticky, "sticky")
      leaf_dir = Path.join(sub_dir, "leaf")
      File.mkdir_p!(leaf_dir)
      File.mkdir_p!(dest_sticky)
      script = Path.join(leaf_dir, "run.sh")
      File.write!(script, "#!/bin/sh\necho ok\n")
      File.chmod!(script, 0o740)
      File.chmod!(leaf_dir, 0o700)
      {_, 0} = System.cmd("chmod", ["--", "1770", sub_dir])

      on_exit(fn ->
        if File.exists?(sub_dir), do: File.chmod(sub_dir, 0o700)

        if File.exists?(Path.join(dest_sticky, "sticky")),
          do: File.chmod(Path.join(dest_sticky, "sticky"), 0o700)

        File.rm_rf(scratch_sticky)
      end)

      assert :ok = ProjectMove.move_scratch_files(scratch_sticky, dest_sticky)
      assert Bitwise.band(File.lstat!(Path.join(dest_sticky, "sticky")).mode, 0o7777) == 0o1770
      assert Bitwise.band(File.lstat!(Path.join(dest_sticky, "sticky/leaf")).mode, 0o777) == 0o700

      assert Bitwise.band(File.lstat!(Path.join(dest_sticky, "sticky/leaf/run.sh")).mode, 0o777) ==
               0o740

      refute File.exists?(scratch_sticky)

      # Case 4: Fails with {:mode_not_preserved, ...} and leaves src intact if special bits are stripped.
      {:scratch, scratch_drop} =
        WorkingFolder.scratch("sticky-drop-src-#{System.unique_integer([:positive])}")

      dest_drop = Path.join(dir, "sticky-drop-dst")
      sticky_drop = Path.join(scratch_drop, "sticky-drop")
      File.mkdir_p!(sticky_drop)
      File.mkdir_p!(dest_drop)
      File.write!(Path.join(sticky_drop, "item.txt"), "keep untouched")
      {_, 0} = System.cmd("chmod", ["--", "1770", sticky_drop])

      on_exit(fn ->
        if File.exists?(sticky_drop), do: File.chmod(sticky_drop, 0o700)
        File.rm_rf(scratch_drop)
      end)

      strip_special_bits = fn path, mode -> File.chmod(path, Bitwise.band(mode, 0o777)) end

      assert {:error, {:file_move_failed, ^sticky_drop, {:mode_not_preserved, _, 0o1770, 0o770}}} =
               ProjectMove.move_scratch_files(
                 scratch_drop,
                 dest_drop,
                 chmod_fn: strip_special_bits
               )

      assert File.read!(Path.join(sticky_drop, "item.txt")) == "keep untouched"
      refute File.exists?(Path.join(dest_drop, "sticky-drop"))
    end
  end

  defmodule RestartEditingProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider

    alias Minga.Test.SessionSlowMockProvider

    @impl MingaAgent.Provider
    def start_link(opts) do
      if hook = Keyword.get(opts, :on_start), do: hook.(opts)
      SessionSlowMockProvider.start_link(opts)
    end

    @impl MingaAgent.Provider
    defdelegate send_prompt(pid, request), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate continue(pid, request), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate abort(pid, request_id), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate new_session(pid), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate get_state(pid), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate set_model(pid, model), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate get_available_models(pid), to: SessionSlowMockProvider
  end

  describe "atomic scratch transfer guarantees (#6119)" do
    test "refuses moving scratch into itself or a subdirectory of itself", %{tmp_dir: dir} do
      session_id = "session-self-move-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      File.write!(Path.join(scratch_dir, "keep.txt"), "safe")

      sub_dir = Path.join(scratch_dir, "nested/target")
      target_self = scratch_dir

      assert {:error, {:cannot_move_into_self, ^target_self}} =
               ProjectMove.move_scratch_files(scratch_dir, target_self)

      assert {:error, {:cannot_move_into_self, ^sub_dir}} =
               ProjectMove.move_scratch_files(scratch_dir, sub_dir)

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      assert {:error, {:cannot_move_into_self, ^sub_dir}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, sub_dir},
                 true,
                 session_id: session_id,
                 review_context: clean_context
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(Path.join(scratch_dir, "keep.txt")) == "safe"
      _ = dir
    end

    test "creates independent copies, preserves modes and symlinks, refuses dangling symlink collisions, and rolls back on mid-transfer errors",
         %{tmp_dir: dir} do
      id = "session-atomic-copy-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)

      on_exit(fn ->
        if File.exists?(Path.join(scratch_dir, "ro_dir")),
          do: File.chmod(Path.join(scratch_dir, "ro_dir"), 0o700)

        File.rm_rf(scratch_dir)
      end)

      File.write!(Path.join(scratch_dir, "a_secret.txt"), "private")
      File.chmod!(Path.join(scratch_dir, "a_secret.txt"), 0o600)
      File.write!(Path.join(scratch_dir, "b_run.sh"), "#!/bin/sh\necho ok\n")
      File.chmod!(Path.join(scratch_dir, "b_run.sh"), 0o755)
      File.ln_s!("a_secret.txt", Path.join(scratch_dir, "c_link"))

      ro_dir = Path.join(scratch_dir, "ro_dir")
      File.mkdir_p!(ro_dir)
      File.write!(Path.join(ro_dir, "inside.txt"), "ro-data")
      File.chmod!(ro_dir, 0o555)

      # Dangling symlink collision refused without overwriting destination.
      dangling_target = Path.join(dir, "dangling-collision-target")
      File.mkdir_p!(dangling_target)
      dangling_dst = Path.join(dangling_target, "a_secret.txt")
      File.ln_s!("/nonexistent/dangling", dangling_dst)

      assert {:error, {:collision, ^dangling_dst}} =
               ProjectMove.move_scratch_files(scratch_dir, dangling_target)

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling_dst)

      # Mid-transfer publish failure rolls back already-staged entries cleanly.
      fail_target = Path.join(dir, "mid-fail-target")
      File.mkdir_p!(fail_target)

      fail_second = fn tmp, dst ->
        if Path.basename(dst) == "b_run.sh", do: {:error, :eio}, else: File.ln(tmp, dst)
      end

      assert {:error, {:file_move_failed, _, :eio}} =
               ProjectMove.move_scratch_files(scratch_dir, fail_target, link_fn: fail_second)

      refute File.exists?(Path.join(fail_target, "a_secret.txt"))
      refute File.exists?(Path.join(fail_target, "b_run.sh"))
      assert File.read!(Path.join(scratch_dir, "a_secret.txt")) == "private"

      # Directory sync failure rolls back staged files and leaves scratch intact.
      sync_target = Path.join(dir, "sync-fail-target")
      File.mkdir_p!(sync_target)
      {:ok, sync_calls} = start_supervised({Agent, fn -> 0 end}, id: :sync_fail_calls)

      fail_sync = fn _path ->
        count = Agent.get_and_update(sync_calls, fn n -> {n + 1, n + 1} end)
        if count >= 2, do: {:error, :eio}, else: :ok
      end

      assert {:error, _reason} =
               ProjectMove.move_scratch_files(scratch_dir, sync_target, sync_dir_fn: fail_sync)

      refute File.exists?(Path.join(sync_target, "a_secret.txt"))
      assert File.read!(Path.join(scratch_dir, "a_secret.txt")) == "private"

      # Successful transfer preserves modes, symlink target, and removes scratch.
      ok_target = Path.join(dir, "atomic-ok-target")
      File.mkdir_p!(ok_target)

      on_exit(fn ->
        dst_ro = Path.join(ok_target, "ro_dir")
        if File.exists?(dst_ro), do: File.chmod(dst_ro, 0o700)
      end)

      assert :ok = ProjectMove.move_scratch_files(scratch_dir, ok_target)
      assert File.read!(Path.join(ok_target, "a_secret.txt")) == "private"
      {:ok, secret_stat} = File.lstat(Path.join(ok_target, "a_secret.txt"))
      {:ok, run_stat} = File.lstat(Path.join(ok_target, "b_run.sh"))
      {:ok, ro_stat} = File.lstat(Path.join(ok_target, "ro_dir"))
      assert Bitwise.band(secret_stat.mode, 0o777) == 0o600
      assert Bitwise.band(run_stat.mode, 0o777) == 0o755
      assert Bitwise.band(ro_stat.mode, 0o777) == 0o555
      assert {:ok, "a_secret.txt"} = File.read_link(Path.join(ok_target, "c_link"))
      assert File.read!(Path.join([ok_target, "ro_dir", "inside.txt"])) == "ro-data"
      refute File.exists?(scratch_dir)
    end

    test "falls back to check-then-rename on :enotsup without replacing existing entries or mutating scratch",
         %{tmp_dir: dir} do
      id = "session-enotsup-merge-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = WorkingFolder.scratch(id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      File.write!(Path.join(scratch_dir, "secret.txt"), "private-data")
      File.chmod!(Path.join(scratch_dir, "secret.txt"), 0o600)

      collision_dir = Path.join(dir, "enotsup-merge-collision")
      File.mkdir_p!(collision_dir)
      dangling_dst = Path.join(collision_dir, "secret.txt")

      race_enotsup = fn _tmp, dst ->
        if Path.basename(dst) == "secret.txt", do: File.ln_s!("/missing/target", dst)
        {:error, :enotsup}
      end

      assert {:error, {:collision, ^dangling_dst}} =
               ProjectMove.move_scratch_files(scratch_dir, collision_dir, link_fn: race_enotsup)

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dangling_dst)

      target_dir = Path.join(dir, "enotsup-merge-target")
      File.mkdir_p!(target_dir)
      enotsup_link = fn _tmp, _dst -> {:error, :enotsup} end

      assert :ok =
               ProjectMove.move_scratch_files(scratch_dir, target_dir, link_fn: enotsup_link)

      copied = Path.join(target_dir, "secret.txt")
      assert File.read!(copied) == "private-data"
      {:ok, stat} = File.lstat(copied)
      assert Bitwise.band(stat.mode, 0o777) == 0o600
      refute File.exists?(scratch_dir)
    end

    test "refuses move before committing when scratch root is readable but not writable", %{
      tmp_dir: dir
    } do
      {uid_str, 0} = System.cmd("id", ["-u"])

      if String.trim(uid_str) != "0" do
        session_id = "session-ro-root-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        File.write!(Path.join(scratch_dir, "keep.txt"), "safe")
        File.chmod!(scratch_dir, 0o500)

        on_exit(fn ->
          if File.exists?(scratch_dir), do: File.chmod(scratch_dir, 0o700)
          File.rm_rf(scratch_dir)
        end)

        target_dir = Path.join(dir, "ro-root-target")
        File.mkdir_p!(Path.join(target_dir, ".git"))
        {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

        session =
          start_session(
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        clean_context = %{
          displayed_pending?: false,
          buffers: [],
          events_registry: Minga.Events.default_registry(),
          acquire_opts: [swap_dir: nil]
        }

        assert {:error, {:file_move_failed, ^scratch_dir, :eacces}} =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:existing, canon_target},
                   true,
                   session_id: session_id,
                   review_context: clean_context
                 )

        assert Session.working_folder(session) == scratch
        assert File.read!(Path.join(scratch_dir, "keep.txt")) == "safe"
        refute File.exists?(Path.join(canon_target, "keep.txt"))
      end
    end

    test "reversible retirement restores on pre-delete mismatch, preserves conflict dir, and warns on late unlink failure",
         %{tmp_dir: dir} do
      test_pid = self()

      # Case 1: missing destination copy before deletion restores full source set without deleting anything.
      id_del = "session-retire-precheck-#{System.unique_integer([:positive])}"
      {:scratch, scratch_del} = WorkingFolder.scratch(id_del)
      on_exit(fn -> File.rm_rf(scratch_del) end)
      File.write!(Path.join(scratch_del, "a_ok.txt"), "ok-content")
      File.write!(Path.join(scratch_del, "b_keep.txt"), "keep-content")
      target_del = Path.join(dir, "retire-precheck-target")
      File.mkdir_p!(target_del)

      delete_dst = fn
        :before_delete_retired, retire_dir ->
          send(test_pid, {:retire_dir_del, retire_dir})
          File.rm!(Path.join(target_del, "b_keep.txt"))
          :ok

        _stage, _retire_dir ->
          :ok
      end

      assert {:error, {:incomplete_transfer, ^target_del, preserved}} =
               ProjectMove.move_scratch_files(scratch_del, target_del,
                 retirement_hook_fn: delete_dst
               )

      assert_receive {:retire_dir_del, retire_dir_del}
      refute File.exists?(retire_dir_del)

      assert preserved ==
               Enum.sort([
                 Path.join(scratch_del, "a_ok.txt"),
                 Path.join(scratch_del, "b_keep.txt")
               ])

      assert File.read!(Path.join(scratch_del, "a_ok.txt")) == "ok-content"
      assert File.read!(Path.join(scratch_del, "b_keep.txt")) == "keep-content"

      # Case 2: restore conflict preserves empty conflicting dir, keeps 0o555 on retired dir, and reports retired_path.
      id_conflict = "session-retire-conflict-merge-#{System.unique_integer([:positive])}"
      {:scratch, scratch_conflict} = WorkingFolder.scratch(id_conflict)
      ro_conflict = Path.join(scratch_conflict, "ro_sub")
      File.mkdir_p!(ro_conflict)
      File.write!(Path.join(ro_conflict, "nested.txt"), "keep-in-retire")
      File.chmod!(ro_conflict, 0o555)
      late_conflict = Path.join(scratch_conflict, "late.txt")
      target_conflict = Path.join(dir, "retire-conflict-merge-target")
      File.mkdir_p!(target_conflict)

      on_exit(fn ->
        if File.exists?(ro_conflict), do: File.chmod(ro_conflict, 0o700)

        if File.exists?(Path.join(target_conflict, "ro_sub")),
          do: File.chmod(Path.join(target_conflict, "ro_sub"), 0o700)

        File.rm_rf(scratch_conflict)
      end)

      trigger_conflict = fn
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

      assert {:error, {:incomplete_transfer, ^target_conflict, [unrestored_retired]}} =
               ProjectMove.move_scratch_files(scratch_conflict, target_conflict,
                 retirement_hook_fn: trigger_conflict
               )

      assert_receive {:retire_dir_conflict, retire_dir_conflict}
      assert_receive {:conflict_dir_id, conflict_dir_id}

      on_exit(fn ->
        if File.exists?(unrestored_retired), do: File.chmod(unrestored_retired, 0o700)
        File.rm_rf(retire_dir_conflict)
      end)

      assert unrestored_retired == Path.join(retire_dir_conflict, "ro_sub")
      {:ok, retired_stat} = File.lstat(unrestored_retired)
      assert Bitwise.band(retired_stat.mode, 0o777) == 0o555
      {:ok, conflict_stat} = File.lstat(ro_conflict)
      assert Minga.Core.FileIdentity.from_stat(conflict_stat) == conflict_dir_id
      assert Bitwise.band(conflict_stat.mode, 0o777) == 0o711
      assert File.ls!(ro_conflict) == []

      # Case 3: late unlink failure after one retired entry is deleted finishes cleanly and preserves leftover.
      id_late = "session-retire-late-merge-#{System.unique_integer([:positive])}"
      {:scratch, scratch_late} = WorkingFolder.scratch(id_late)
      on_exit(fn -> File.rm_rf(scratch_late) end)
      File.write!(Path.join(scratch_late, "a_deleted.txt"), "moved-a")
      File.write!(Path.join(scratch_late, "b_stuck.txt"), "moved-b")
      target_late = Path.join(dir, "retire-late-merge-target")
      File.mkdir_p!(target_late)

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

      assert :ok =
               ProjectMove.move_scratch_files(scratch_late, target_late,
                 retirement_hook_fn: record_retire_dir,
                 retire_rm_fn: fail_second_rm
               )

      assert_receive {:retire_dir_late, retire_dir_late}
      on_exit(fn -> File.rm_rf(retire_dir_late) end)
      assert File.read!(Path.join(target_late, "a_deleted.txt")) == "moved-a"
      assert File.read!(Path.join(target_late, "b_stuck.txt")) == "moved-b"
      refute File.exists?(scratch_late)
      assert File.read!(Path.join(retire_dir_late, "b_stuck.txt")) == "moved-b"
      refute File.exists?(Path.join(retire_dir_late, "a_deleted.txt"))
    end

    test "formats post-commit incomplete_transfer and cannot_move_into_self notices without raw tuples",
         %{tmp_dir: dir} do
      session_id = "session-post-commit-format-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)
      kept = Path.join(scratch_dir, "keep.txt")
      target_dir = Path.join(dir, "format-target")
      File.mkdir_p!(Path.join(target_dir, ".git"))
      {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)
      sub_target = Path.join(scratch_dir, "sub")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      base_state = attach_session(make_state(dir), session_id, session)

      ref_1 = make_ref()
      state_1 = EditorState.begin_project_move(base_state, session_id, ref_1)

      after_1 =
        ProjectMove.receive_event(
          state_1,
          {:moved, session_id, canon_target, :prompt, ref_1, session, 0,
           {:committed_with_error, canon_target, {:incomplete_transfer, canon_target, [kept]}}}
        )

      notice_1 = after_1.shell_runtime.state.notice.message
      assert notice_1 =~ "kept 1 scratch entry"
      refute notice_1 =~ "{:incomplete_transfer"

      ref_2 = make_ref()
      state_2 = EditorState.begin_project_move(base_state, session_id, ref_2)

      after_2 =
        ProjectMove.receive_event(
          state_2,
          {:moved, session_id, canon_target, :prompt, ref_2, session, 0,
           {:committed_with_error, canon_target, {:cannot_move_into_self, sub_target}}}
        )

      notice_2 = after_2.shell_runtime.state.notice.message
      assert notice_2 =~ "cannot move scratch workspace into itself"
      refute notice_2 =~ "{:cannot_move_into_self"
    end

    test "refuses .git collision before creating target or committing when promoting git-initialized scratch",
         %{tmp_dir: dir} do
      session_id = "session-git-scratch-collision-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      assert :ok = Minga.Git.System.init_repo(scratch_dir)
      draft = Path.join(scratch_dir, "draft.txt")
      File.write!(draft, "keep-in-scratch")

      new_target = Path.join(dir, "new-git-collision-project")
      expected_git = Path.join(new_target, ".git")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      # prepare_move still prompts so users can move chat only (leaving the Scratch repo intact).
      assert {:prompt_scratch_confirm, pending} =
               ProjectMove.prepare_move(session_id, session, new_target, :prompt)

      assert pending.target == {:create, new_target}
      refute File.exists?(new_target)

      assert {:error, {:collision, ^expected_git}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 session_id: session_id,
                 review_context: clean_context
               )

      assert Session.working_folder(session) == scratch
      assert File.read!(draft) == "keep-in-scratch"
      refute File.exists?(new_target)

      # Choosing move_files?: false succeeds and leaves the Scratch repository in place.
      assert {:ok, canon_new_target, true, false} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 false,
                 session_id: session_id,
                 review_context: clean_context
               )

      assert Session.working_folder(session) == {:project, canon_new_target}
      assert File.dir?(Path.join(scratch_dir, ".git"))
      assert File.read!(draft) == "keep-in-scratch"
    end

    test "refuses read-only existing project before committing and retries cleanly after restoring write permission",
         %{tmp_dir: dir} do
      {uid_str, 0} = System.cmd("id", ["-u"])

      if String.trim(uid_str) != "0" do
        session_id = "session-ro-dest-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        draft = Path.join(scratch_dir, "draft.txt")
        File.write!(draft, "keep-until-writable")
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        target_dir = Path.join(dir, "ro-existing-target")
        File.mkdir_p!(Path.join(target_dir, ".git"))
        {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)
        File.chmod!(canon_target, 0o555)

        on_exit(fn ->
          if File.exists?(canon_target), do: File.chmod(canon_target, 0o755)
        end)

        session =
          start_session(
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        clean_context = %{
          displayed_pending?: false,
          buffers: [],
          events_registry: Minga.Events.default_registry(),
          acquire_opts: [swap_dir: nil]
        }

        assert {:error, {:mkdir_failed, ^canon_target, :eacces}} =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:existing, canon_target},
                   true,
                   session_id: session_id,
                   review_context: clean_context
                 )

        assert Session.working_folder(session) == scratch
        assert File.read!(draft) == "keep-until-writable"

        assert Enum.filter(File.ls!(canon_target), &String.starts_with?(&1, ".minga-stage-")) ==
                 []

        File.chmod!(canon_target, 0o755)

        assert {:ok, ^canon_target, false, true} =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:existing, canon_target},
                   true,
                   session_id: session_id,
                   review_context: clean_context
                 )

        assert Session.working_folder(session) == {:project, canon_target}
        assert File.read!(Path.join(canon_target, "draft.txt")) == "keep-until-writable"
        refute File.exists?(scratch_dir)
      end
    end

    test "removes newly created target directory completely when Session refuses commit after prestaging",
         %{tmp_dir: dir} do
      session_id = "session-prestage-rollback-create-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      draft = Path.join(scratch_dir, "draft.txt")
      File.write!(draft, "keep-in-scratch")

      new_target = Path.join(dir, "refused-after-prestage")

      session =
        start_session(
          session_id: session_id,
          provider_opts: [working_folder: scratch, project_root: scratch_dir]
        )

      clean_context = %{
        displayed_pending?: false,
        buffers: [],
        events_registry: Minga.Events.default_registry(),
        acquire_opts: [swap_dir: nil]
      }

      test_pid = self()

      refuse_after_prestage = fn ->
        if File.dir?(new_target) do
          has_prestage? =
            Enum.any?(File.ls!(new_target), &String.starts_with?(&1, ".minga-stage-"))

          send(test_pid, {:saw_prestage, has_prestage?})
          %{clean_context | displayed_pending?: true}
        else
          clean_context
        end
      end

      assert {:error, {:unreviewed_edits, _label}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:create, new_target},
                 true,
                 session_id: session_id,
                 review_context: clean_context,
                 refresh_review_context: refuse_after_prestage
               )

      assert_receive {:saw_prestage, true}
      assert Session.working_folder(session) == scratch
      assert File.read!(draft) == "keep-in-scratch"
      refute File.exists?(new_target)
    end

    test "preserves macOS resource fork and extended attributes across same-volume scratch promotion",
         %{tmp_dir: dir} do
      if :os.type() == {:unix, :darwin} do
        session_id = "session-rsrc-fork-#{System.unique_integer([:positive])}"
        {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
        on_exit(fn -> File.rm_rf(scratch_dir) end)

        src = Path.join(scratch_dir, "asset.txt")
        File.write!(src, "main-data")
        File.write!(src <> "/..namedfork/rsrc", "resource-fork-payload")
        {_, 0} = System.cmd("/usr/bin/xattr", ["-w", "user.minga", "keep-me", "--", src])

        proto_dir = Path.join(scratch_dir, "prototype")
        File.mkdir_p!(proto_dir)
        File.write!(Path.join(proto_dir, "index.html"), "<h1>proto</h1>")

        {_, 0} =
          System.cmd("/usr/bin/xattr", [
            "-w",
            "com.apple.metadata:kMDItemFinderComment",
            "prototype note",
            "--",
            proto_dir
          ])

        target_dir = Path.join(dir, "rsrc-fork-target")
        File.mkdir_p!(Path.join(target_dir, ".git"))
        {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

        session =
          start_session(
            session_id: session_id,
            provider_opts: [working_folder: scratch, project_root: scratch_dir]
          )

        clean_context = %{
          displayed_pending?: false,
          buffers: [],
          events_registry: Minga.Events.default_registry(),
          acquire_opts: [swap_dir: nil]
        }

        assert {:ok, ^canon_target, false, true} =
                 ProjectMove.execute_move_io(
                   session,
                   scratch,
                   {:existing, canon_target},
                   true,
                   session_id: session_id,
                   review_context: clean_context
                 )

        dst = Path.join(canon_target, "asset.txt")
        dst_proto_dir = Path.join(canon_target, "prototype")
        assert Session.working_folder(session) == {:project, canon_target}
        assert File.read!(dst) == "main-data"
        assert File.read!(dst <> "/..namedfork/rsrc") == "resource-fork-payload"
        assert {"keep-me\n", 0} = System.cmd("/usr/bin/xattr", ["-p", "user.minga", "--", dst])
        assert File.read!(Path.join(dst_proto_dir, "index.html")) == "<h1>proto</h1>"

        assert {"prototype note\n", 0} =
                 System.cmd("/usr/bin/xattr", [
                   "-p",
                   "com.apple.metadata:kMDItemFinderComment",
                   "--",
                   dst_proto_dir
                 ])

        refute File.exists?(scratch_dir)
      end
    end
  end
end
