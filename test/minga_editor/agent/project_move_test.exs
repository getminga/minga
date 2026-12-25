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
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolApproval
  alias MingaAgent.Tools
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskWorkflow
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
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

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
          :compaction_settled
        )
        |> await_event()
        |> await_event()

      {:ok, canon_bg} = Minga.Project.Root.canonical_path(bg_target)
      assert Session.working_folder(session) == {:project, canon_bg}
      assert ProjectMove.pending_tool_moves(bg_drained) == %{}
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
        |> ProjectMove.submit_target(blocked_target)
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

    test "activates the committed folder in sync with Session when post-commit scratch transfer fails",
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

      assert Session.working_folder(session) == {:project, canon_target}
      assert after_state.workspace.file_tree.project_root == canon_target

      assert [%{level: :error, title: title, body: body}] =
               after_state.feedback.notifications.items

      assert title =~ "Moved chat to"
      assert title =~ "scratch transfer failed"
      assert body =~ "already exists"
      refute ProjectMove.moving_session?(after_state, session)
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

    test "does not delete target directory or moved files if finalize_scratch_after_move fails after change_working_folder succeeds",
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

      # After target_dir is created and before finalize_scratch_after_move runs,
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
      assert Session.working_folder(session) == {:project, canon_target}
      assert File.dir?(canon_target)
      assert File.read!(Path.join(canon_target, "already_there.ex")) == "keep me\n"
      assert File.read!(scratch_file) == "defmodule Notes do end\n"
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
end
