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
  end
end
