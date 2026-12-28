defmodule MingaEditor.Agent.ProjectCreationTest do
  # Project creation starts real Git processes.
  use ExUnit.Case, async: false

  import Minga.Test.ProjectMoveFixture, only: [make_state: 1, make_state: 2, await_event: 1]

  alias Minga.Project
  alias Minga.Test.Call
  alias Minga.UserPaths
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Commands.Launchpad
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.NewProjectModal
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
  alias MingaEditor.State.RenderCorrelation

  @moduletag timeout: 30_000

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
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

      buffer = start_supervised!({Minga.Buffer.Process, content: "open before project creation"})
      state = make_state(dir, buffer)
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

      assert body =~ UserPaths.collapse_home(canonical)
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
               "Created project: #{UserPaths.collapse_home(canon_first)}"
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
               "Created project: #{UserPaths.collapse_home(canonical)}"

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
      first_path = Path.join(dir, "first-app")
      second_path = Path.join(dir, "second-app")

      submitting =
        dir
        |> make_state()
        |> ProjectCommands.execute(:project_new)
        |> Launchpad.new_project_modal_change(first_path)
        |> Launchpad.new_project_modal_submit()

      assert {:new_project,
              %NewProjectPayload{submitting?: true, path_text: ^first_path} = payload} =
               submitting.shell_runtime.state.modal

      assert NewProjectPayload.update_path(payload, second_path) == payload

      assert submitting ==
               submitting
               |> Launchpad.new_project_modal_change(second_path)
               |> Launchpad.new_project_modal_submit()

      done = await_event(submitting)
      assert File.dir?(Path.join(first_path, ".git"))
      refute File.exists?(second_path)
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
      assert :ok = Task.await(holder, Call.timeout())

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
      assert :ok = Task.await(holder_2, Call.timeout())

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
      assert :ok = Task.await(holder, Call.timeout())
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
      assert :ok = Task.await(rollback_holder, Call.timeout())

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
end
