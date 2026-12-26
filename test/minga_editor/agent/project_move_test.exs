defmodule MingaEditor.Agent.ProjectMoveTest do
  # Real scratch publication uses Git and, on macOS, cp and xattr subprocesses.
  use ExUnit.Case, async: false

  import Minga.Test.ProjectMoveFixture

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
  alias MingaAgent.ToolApproval.MoveBinding
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.Tools
  alias MingaAgent.Tools.MoveToProject, as: MoveTool
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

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

  defp stop_and_wait(session) do
    ref = Process.monitor(session)
    GenServer.stop(session, :normal)
    assert_receive {:DOWN, ^ref, :process, ^session, :normal}
  end

  defp await_move_ok(state, session_id) do
    assert_receive {:project_move_event,
                    {:prepared, _, ^session_id, _, :tool, {:ready, _, _}} = prepared}

    state = ProjectMove.receive_event(state, prepared)

    assert_receive {:project_move_event,
                    {:moved, _, ^session_id, _, :tool, {:ok, _, _, _}} = moved}

    ProjectMove.receive_event(state, moved)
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

  describe "move guards" do
    test "a destination renamed during final review validation is refused before commit", %{
      tmp_dir: dir
    } do
      source = Path.join(dir, "source")
      destination = Path.join(dir, "destination")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(destination, ".git"))

      owner = self()
      starts = :atomics.new(1, [])
      hold_scan = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(owner, {:provider_restarting, self()})
          receive do: (:proceed_restart -> :ok)
        end
      end

      session =
        start_session(
          provider: PostCommitHookProvider,
          provider_opts: [
            working_folder: {:project, source},
            project_root: source,
            on_start: on_start
          ]
        )

      session_id = Session.session_id(session)

      buffer =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _} =
               Registry.register(Minga.Buffer.Registry, Path.join(source, "held.ex"), nil)

             send(owner, {:shim_registered, self()})
             mid_scan_shim_loop(hold_scan, owner)
           end},
          id: make_ref()
        )

      assert_receive {:shim_registered, ^buffer}

      move =
        Task.async(fn ->
          ProjectMove.execute_move_io(
            session,
            {:project, source},
            {:existing, destination},
            false,
            session_id: session_id,
            review_context: %{
              displayed_pending?: false,
              buffers: [buffer],
              events_registry: Events.default_registry(),
              acquire_opts: [swap_dir: nil]
            }
          )
        end)

      assert_receive {:provider_restarting, gate}
      :atomics.put(hold_scan, 1, 1)
      send(gate, :proceed_restart)

      assert_receive {:scanning_second_buffer, ^buffer}
      File.rename!(destination, Path.join(dir, "moved-away"))
      send(buffer, :proceed_second_buffer)

      assert {:error, {:destination_changed, ^destination}} = Task.await(move)
      assert Session.working_folder(session) == {:project, source}
    end

    test "a timed-out move guards export until the Session settles", %{tmp_dir: dir} do
      source = Path.join(dir, "source")
      destination = Path.join(dir, "destination")
      File.mkdir_p!(Path.join(source, ".git"))
      File.mkdir_p!(Path.join(destination, ".git"))

      owner = self()
      starts = :atomics.new(1, [])

      on_start = fn _opts ->
        if :atomics.add_get(starts, 1, 1) == 2 do
          send(owner, {:provider_restarting, self()})
          receive do: (:proceed_restart -> :ok)
        end
      end

      session =
        start_session(
          provider: PostCommitHookProvider,
          provider_opts: [
            working_folder: {:project, source},
            project_root: source,
            on_start: on_start
          ]
        )

      session_id = Session.session_id(session)

      moving =
        dir
        |> make_state()
        |> attach_session(session_id, session)
        |> ProjectMove.submit_target(destination,
          session_call_opts: [timeout: 40, probe_timeout: 40]
        )
        |> await_event()

      assert_receive {:provider_restarting, gate}

      assert_receive {:project_move_event,
                      {:moved, _, ^session_id, ^destination, :prompt, {:error, :move_timed_out}} =
                        result}

      timed_out = ProjectMove.receive_event(moving, result)
      assert ProjectMove.moving_session?(timed_out, session)

      assert {:error, "Wait for the project move to finish before running this command."} =
               SlashCommand.execute(timed_out, "/export")

      send(gate, :proceed_restart)
      settled = await_event(timed_out)
      refute ProjectMove.moving_session?(settled, session)
      assert Session.working_folder(session) == {:project, source}
    end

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
          provider: Native,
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
            MingaAgent.Credentials.snapshot(
              MingaAgent.Test.ModelSelectionFixture.oauth_fixture_opts(dir)
            )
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
end
