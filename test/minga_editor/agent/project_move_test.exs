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

    test "keeps both staged and source files on snapshot_commit_uncertain after record rename", %{
      tmp_dir: dir
    } do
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

      assert {:error, {:snapshot_commit_uncertain, :after_rename}} =
               ProjectMove.execute_move_io(session, scratch, {:existing, canon_target}, true)

      # Both staged destination files and original scratch files survive when post-rename sync is uncertain.
      assert File.read!(Path.join(canon_target, "proto.ex")) == "defmodule Proto do end"
      assert File.read!(proto) == "defmodule Proto do end"

      # A restart loads the new folder from the renamed record and finds its staged files intact.
      restarted =
        start_session(
          persist?: true,
          session_store_dir: store_dir,
          provider_opts: [working_folder: {:project, canon_target}, project_root: canon_target]
        )

      assert :ok = Session.load_session(restarted, session_id)
      assert Session.working_folder(restarted) == {:project, canon_target}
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

      # 2. Atomic save replaces src a_file.txt during staging; commit cleanup retains newer src a_file.txt and reports incomplete_transfer.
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

      assert {:error, {:incomplete_transfer, ^canon_exdev, [^src_a]}} =
               ProjectMove.execute_move_io(
                 session,
                 scratch,
                 {:existing, canon_exdev},
                 true,
                 link_fn: replace_src_on_z
               )

      assert File.read!(Path.join(canon_exdev, "a_file.txt")) == "v1-a"
      assert File.read!(Path.join(canon_exdev, "z_file.txt")) == "v1-z"
      assert File.read!(src_a) == "newer-source-never-copied"
      refute File.exists?(src_z)
      refute File.exists?(ro_dir)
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
          File.rm!(Path.join(canon_target, "a_keep.txt"))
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

      assert {:error, {:incomplete_transfer, ^canon_target, retained} = err} =
               ProjectMove.execute_move_io(
                 session_deleted,
                 folder_deleted,
                 {:existing, canon_target},
                 true
               )

      assert Enum.sort(retained) == Enum.sort([src_keep, src_done])
      assert Session.working_folder(session_deleted) == {:project, canon_target}
      assert File.read!(src_keep) == "must-survive"
      assert File.read!(src_done) == "moved-fine"
      assert File.read!(Path.join(canon_target, "b_done.txt")) == "moved-fine"
      assert File.dir?(scratch_deleted)

      # Editor activates the committed project while publishing the incomplete-transfer warning.
      state =
        make_state(dir)
        |> attach_session(id_deleted, session_deleted)
        |> ProjectMove.receive_event({:moved, id_deleted, canon_target, :prompt, {:error, err}})

      assert state.workspace.file_tree.project_root == canon_target
      assert state.shell_runtime.state.notice.message == ProjectMove.format_error(err)
      assert state.shell_runtime.state.notice.message =~ "kept 2 scratch entries"

      # Case 2: staged destination file atomically replaced before session commit.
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
          tmp = dst <> ".tmp"
          File.write!(tmp, "external-edit")
          File.rename!(tmp, dst)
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

      assert {:error, {:incomplete_transfer, ^canon_replaced, [^src_replaced]}} =
               ProjectMove.execute_move_io(
                 session_replaced,
                 folder_replaced,
                 {:existing, canon_replaced},
                 true
               )

      assert Session.working_folder(session_replaced) == {:project, canon_replaced}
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

      assert {:error, {:incomplete_transfer, ^canon_unlink, [^src_locked]}} =
               ProjectMove.execute_move_io(
                 session_unlink,
                 folder_unlink,
                 {:existing, canon_unlink},
                 true
               )

      assert File.read!(src_locked) == "still-here"
      assert File.read!(Path.join(canon_unlink, "locked.txt")) == "still-here"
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
            {:"$gen_call", _from_timeout, {:change_working_folder, _folder, ref}} ->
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
