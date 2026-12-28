defmodule MingaEditor.Agent.ProjectMoveRestartRecoveryTest do
  use ExUnit.Case, async: true

  import Minga.Test.ProjectMoveFixture
  import Minga.Test.ProjectMoveSessionGate, only: [blocking_session_loop: 3]

  alias Minga.Project
  alias Minga.Project.MoveCoordinator
  alias Minga.Test.Call
  alias Minga.UserPaths
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.UI.NotificationCenter
  alias MingaEditor.UI.Prompt.MoveToProjectConfirm

  @move_coordinator __MODULE__.Claims
  @journal __MODULE__.Journal

  setup_all do
    start_supervised!({MoveCoordinator, name: @move_coordinator})
    start_move_journal!(@journal)
    :ok
  end

  defp recovery_state(dir), do: portable_state(dir, @move_coordinator)

  defp start_move_session(opts),
    do: start_session(Keyword.put_new(opts, :event_log_server, @journal))

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  defp start_recovery_peer(folder, mode \\ false) do
    owner = self()

    start_supervised!({Task, fn -> blocking_session_loop(owner, folder, mode) end},
      id: make_ref()
    )
  end

  # Start at the execution boundary so tests can deliver the result without staging a real copy.
  defp track_execution(state, id, session, source, target, move_files?) do
    ref = make_ref()

    state =
      state
      |> EditorState.begin_project_move(id, ref)
      |> EditorState.start_in_flight_project_move(
        id,
        {ref, session, make_ref()},
        {source, target, move_files?}
      )

    {state, %{ref: ref, session: session, idle_gen: 0}}
  end

  defp move_result(state, attempt, id, target, result) do
    dispatch_editor_event(
      state,
      {:project_move_event, {:moved, attempt, id, target, :tool, result}}
    )
  end

  defp await_restart_reconcile(state, id, session),
    do: dispatch_editor_event(state, restart_result(state, id, session))

  defp restart_result(state, id, session) do
    token = Map.fetch!(state.agent_connection.restart_reconcile_tokens, id)

    assert_receive {:project_move_event,
                    {:session_restarted_reconciled, ^id, ^session, _, _, _, _, ^token}} = result

    result
  end

  describe "move restart recovery" do
    test "retains approval when preparation sees a dead session before restart or stop arrives",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

      # 1. Restart path: old_pid dies while preparing, {:error, :session_unavailable} arrives before session_restarted.
      id_r = "session-dead-prep-restart-#{System.unique_integer([:positive])}"
      {:scratch, dir_r} = scratch_r = WorkingFolder.scratch(id_r)
      on_exit(fn -> File.rm_rf(dir_r) end)

      old_r = start_recovery_peer(scratch_r, :block_reconcile_read)
      target_r = Path.join(dir, "dead-prep-restart-target")
      File.mkdir_p!(Path.join(target_r, ".git"))

      preparing_r =
        base_state
        |> attach_session(id_r, old_r)
        |> ConversationWorkflow.open(id_r)
        |> dispatch_editor_event(
          {:agent_event, old_r, {:move_to_project_requested, id_r, target_r, false}}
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

      new_r = start_recovery_peer(scratch_r)

      done_r =
        after_dead_prep
        |> Conversations.update(id_r, &Conversation.refresh_session_pid(&1, old_r, new_r))
        |> ProjectMove.session_restarted(id_r, old_r, new_r)
        |> await_editor_move_event()
        |> await_editor_move_event()
        |> await_editor_move_event()

      assert Call.call(new_r, :working_folder) == {:project, target_r}
      assert {:ok, %{project_root: ^target_r}} = Conversations.fetch(done_r, id_r)
      assert done_r.agent_connection.preparing_project_moves == %{}
      assert ProjectMove.pending_tool_moves(done_r) == %{}

      # 2. Stop path: old_s dies while preparing and :session_unavailable arrives before session_stopped.
      id_s = "session-dead-prep-stop-#{System.unique_integer([:positive])}"
      {:scratch, dir_s} = scratch_s = WorkingFolder.scratch(id_s)
      on_exit(fn -> File.rm_rf(dir_s) end)

      old_s = start_recovery_peer(scratch_s, :block_reconcile_read)
      target_s = Path.join(dir, "dead-prep-stop-target")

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

    test "a pending or newly approved move does not erase an earlier scratch transfer failure", %{
      tmp_dir: dir
    } do
      workers = start_supervised!(Task.Supervisor)
      first = Path.join(dir, "first")
      second = Path.join(dir, "second")
      for target <- [first, second], do: File.mkdir_p!(Path.join(target, ".git"))

      for order <- [:queued_before_restart, :approved_after_failure] do
        id = "watch-#{order}"
        scratch = {:scratch, Path.join(dir, id)}
        old = start_recovery_peer(scratch)
        replacement = start_recovery_peer({:project, first})

        {executing, attempt} =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, first, true)

        executing =
          if order == :queued_before_restart,
            do: EditorState.put_pending_project_move(executing, id, second),
            else: executing

        restarting =
          executing
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement, task_supervisor: workers)

        reconciliation = restart_result(restarting, id, replacement)
        attempt = Map.put(attempt, :committed_canonical, first)
        collision = {:collision, Path.join(first, "proto.ex")}
        failed = move_result(restarting, attempt, id, first, {:error, collision})

        to_reconcile =
          if order == :approved_after_failure do
            dispatch_editor_event(
              failed,
              {:agent_event, replacement, {:move_to_project_requested, id, second, false}}
            )
          else
            failed
          end

        done =
          to_reconcile
          |> dispatch_editor_event(reconciliation)
          |> await_editor_move_event()
          |> await_editor_move_event()

        assert done.agent_connection.scratch_transfer_watches == %{}
        assert Call.call(replacement, :working_folder) == {:project, second}
        assert {:ok, %{project_root: ^second}} = Conversations.fetch(done, id)
        assert first in Project.known_projects(done.interaction.project_server)
        assert done.shell_runtime.state.notice.message =~ "Moved chat to"
        assert [card] = done.feedback.notifications.items
        assert card.repeat_count == 1
        assert card.title =~ "could not move scratch files"
        assert card.body =~ "already exists"
      end
    end

    test "reports stopped executing move and still observes late worker outcome after terminal stop following scratch acceptance",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
      assert after_stop_1.shell_runtime.state.notice.message =~ UserPaths.collapse_home(target_1)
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
      assert confirmed.shell_runtime.state.notice.message =~ UserPaths.collapse_home(canon_1)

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
      base_state = recovery_state(dir)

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
        start_move_session(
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

      # The real worker above proves result delivery. Inject the result for the remaining lifecycle variants.
      id_s = "session-exit-before-stop"
      scratch_s = {:scratch, Path.join(dir, id_s)}
      old_s = start_recovery_peer(scratch_s)
      target_s = Path.join(dir, "exit-before-stop-target")

      {stopping, attempt_s} =
        recovery_state(dir)
        |> attach_session(id_s, old_s)
        |> ConversationWorkflow.open(id_s)
        |> track_execution(id_s, old_s, scratch_s, target_s, false)

      exited_s =
        move_result(stopping, attempt_s, id_s, target_s, {:error, {:session_exited, :killed}})

      assert {:retired_executing, _, ^scratch_s, ^target_s, false} =
               exited_s.agent_connection.restart_pending_project_moves[id_s]

      stopped = ProjectMove.session_stopped(exited_s, id_s)
      assert stopped.agent_connection.restart_pending_project_moves == %{}
      assert stopped.shell_runtime.state.notice.message =~ "the chat session ended"

      workers = start_supervised!(Task.Supervisor)
      final_target = Path.join(dir, "queued-destination")
      File.mkdir_p!(Path.join(final_target, ".git"))

      for queued? <- [true, false] do
        id = "session-exit-after-scratch-acceptance-#{queued?}"
        scratch = {:scratch, Path.join(dir, id)}
        target = Path.join(dir, "persisted-destination-#{queued?}")
        File.mkdir_p!(Path.join(target, ".git"))
        old = start_recovery_peer(scratch)
        replacement = start_recovery_peer({:project, target})

        {executing, attempt} =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, target, true)

        executing =
          if queued?,
            do: EditorState.put_pending_project_move(executing, id, final_target),
            else: executing

        exited = move_result(executing, attempt, id, target, {:error, {:session_exited, :killed}})

        assert {:retired_executing, _, ^scratch, ^target, true} =
                 exited.agent_connection.restart_pending_project_moves[id]

        recovered =
          exited
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement, task_supervisor: workers)
          |> await_restart_reconcile(id, replacement)

        {expected, done} =
          if queued?,
            do:
              {final_target, recovered |> await_editor_move_event() |> await_editor_move_event()},
            else: {target, recovered}

        assert {:ok, %{project_root: ^expected}} = Conversations.fetch(done, id)
        assert Call.call(replacement, :working_folder) == {:project, expected}
        assert done.shell_runtime.state.notice.message =~ "Moved chat to"

        unless queued?,
          do: assert(done.shell_runtime.state.notice.message =~ "scratch files were not moved")

        assert [card] = done.feedback.notifications.items
        assert card.repeat_count == 1
        assert card.title =~ "scratch files were not moved"
      end
    end

    test "reports unmoved scratch once when a newer move or folder update precedes early-exit reconciliation",
         %{tmp_dir: dir} do
      workers = start_supervised!(Task.Supervisor)
      first = Path.join(dir, "first")
      second = Path.join(dir, "second")
      for target <- [first, second], do: File.mkdir_p!(Path.join(target, ".git"))

      for interleaving <- [:approval, :folder_changed, :different_commit] do
        id = "early-exit-#{interleaving}"
        scratch = {:scratch, Path.join(dir, id)}
        old = start_recovery_peer(scratch)
        replacement = start_recovery_peer({:project, first})

        {executing, attempt} =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, first, true)

        exited =
          dispatch_editor_event(
            executing,
            {:project_move_event,
             {:moved, attempt, id, first, :tool, {:error, {:session_exited, :killed}}}}
          )

        assert {_, ^first, :unmoved} = exited.agent_connection.early_exit_scratch_checks[id]

        restarting =
          exited
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement, task_supervisor: workers)

        reconciliation = restart_result(restarting, id, replacement)

        done =
          case interleaving do
            :approval ->
              restarting
              |> dispatch_editor_event(
                {:agent_event, replacement, {:move_to_project_requested, id, second, false}}
              )
              |> dispatch_editor_event(reconciliation)
              |> await_editor_move_event()
              |> await_editor_move_event()

            :folder_changed ->
              restarting
              |> dispatch_editor_event(
                {:agent_event, replacement, {:working_folder_changed, id, {:project, first}}}
              )
              |> dispatch_editor_event(reconciliation)

            :different_commit ->
              {moving, second_attempt} =
                track_execution(restarting, id, replacement, {:project, first}, second, false)

              second_attempt = Map.put(second_attempt, :commit_receipt, {:committed, 1})

              moved =
                dispatch_editor_event(
                  moving,
                  {:project_move_event,
                   {:moved, second_attempt, id, second, :tool, {:ok, second, false, false}}}
                )

              assert {_, ^first, :unmoved} = moved.agent_connection.early_exit_scratch_checks[id]
              dispatch_editor_event(moved, reconciliation)
          end

        expected_root = if interleaving == :folder_changed, do: first, else: second
        assert {:ok, %{project_root: ^expected_root}} = Conversations.fetch(done, id)
        assert done.agent_connection.early_exit_scratch_checks == %{}
        assert [card] = done.feedback.notifications.items
        assert card.repeat_count == 1
        assert card.title =~ "scratch files were not moved"

        case interleaving do
          :different_commit ->
            assert card.title =~ UserPaths.collapse_home(first)
            assert card.title =~ "chat remains in #{UserPaths.collapse_home(second)}"
            refute card.title =~ "Moved chat"

          :approval ->
            assert card.title =~ "Moved chat to"

          :folder_changed ->
            assert done.shell_runtime.state.notice.message =~ "scratch files were not moved"
        end
      end
    end

    test "a same-target scratch retry can finish before an earlier exit is reconciled", %{
      tmp_dir: dir
    } do
      id_3 = "session-early-exit-same-target-#{System.unique_integer([:positive])}"
      {:scratch, dir_3} = scratch_3 = WorkingFolder.scratch(id_3)
      File.write!(Path.join(dir_3, "proto.ex"), "defmodule ProtoSameTargetRetry do end")
      on_exit(fn -> File.rm_rf(dir_3) end)

      old_3 = start_recovery_peer(scratch_3)
      canon_same = Path.join(dir, "early-exit-same-target")
      File.mkdir_p!(Path.join(canon_same, ".git"))
      ref = make_ref()

      after_exit_3 =
        recovery_state(dir)
        |> attach_session(id_3, old_3)
        |> ConversationWorkflow.open(id_3)
        |> EditorState.begin_project_move(id_3, ref)
        |> EditorState.retain_exited_in_flight_move(id_3, ref, scratch_3, canon_same, true)

      # Replacement session restarts still in Scratch (old_3 exited before persisting).
      new_3 =
        start_move_session(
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
          {:agent_event, new_3, {:move_to_project_requested, id_3, canon_same, false}}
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
    end

    test "retains accepted scratch transfer intent across a worker crash and second restart before crash-reconcile completes",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
        start_move_session(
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
      id_1 = "session-folder-only-retry-#{System.unique_integer([:positive])}"
      {:scratch, dir_1} = scratch_1 = WorkingFolder.scratch(id_1)
      File.write!(Path.join(dir_1, "proto.ex"), "defmodule ProtoFolderOnlyRetry do end")
      on_exit(fn -> File.rm_rf(dir_1) end)

      old_1 = start_recovery_peer(scratch_1)
      target_1 = Path.join(dir, "folder-only-target")
      File.mkdir_p!(Path.join(target_1, ".git"))
      canon_1 = target_1
      ref = make_ref()

      after_exit =
        recovery_state(dir)
        |> attach_session(id_1, old_1)
        |> ConversationWorkflow.open(id_1)
        |> EditorState.begin_project_move(id_1, ref)
        |> EditorState.retain_exited_in_flight_move(id_1, ref, scratch_1, target_1, true)

      new_1 = start_recovery_peer({:project, target_1})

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
      assert err_card.title =~ UserPaths.collapse_home(canon_1)
      assert err_card.title =~ "scratch files were not moved"
    end

    test "restart reconciliation retries without a folder event and resyncs after exhaustion or task-start failure",
         %{tmp_dir: dir} do
      workers = start_supervised!(Task.Supervisor)
      bounded = start_supervised!({Task.Supervisor, max_children: 0}, id: :bounded_reconcile)

      for {condition, mode, opts} <- [
            {:retry, :nil_once, [task_supervisor: workers]},
            {:exhausted, :nil_always, [task_supervisor: workers, max_reconcile_retries: 0]},
            {:start_failure, false, [task_supervisor: bounded]}
          ] do
        id = "reconcile-#{condition}"
        target = Path.join(dir, "target-#{condition}")
        File.mkdir!(target)
        source = {:scratch, Path.join(dir, id)}
        old = start_recovery_peer(source)
        replacement = start_recovery_peer({:project, target}, mode)
        ref = make_ref()

        restarting =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> EditorState.begin_project_move(id, ref)
          |> EditorState.retain_exited_in_flight_move(id, ref, source, target, true)
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement, opts)

        first_read =
          if condition == :start_failure,
            do: restarting,
            else: await_restart_reconcile(restarting, id, replacement)

        assert {^ref, ^target, :unmoved} =
                 first_read.agent_connection.early_exit_scratch_checks[id]

        recovered =
          case condition do
            :retry ->
              assert {:retired_executing, ^ref, ^source, ^target, true} =
                       first_read.agent_connection.restart_pending_project_moves[id]

              assert first_read.agent_connection.restart_reconcile_retries[id] == 1
              retried = await_restart_reconcile(first_read, id, replacement)
              assert [card] = retried.feedback.notifications.items
              assert card.repeat_count == 1
              assert card.title =~ UserPaths.collapse_home(target)
              assert card.title =~ "scratch files were not moved"
              retried

            unresolved ->
              assert {:retired_executing, ^ref, ^target, true} =
                       first_read.agent_connection.pending_folder_resyncs[id]

              assert first_read.agent_connection.restart_pending_project_moves == %{}
              assert first_read.agent_connection.restart_reconcile_retries == %{}
              assert [card] = first_read.feedback.notifications.items
              assert card.repeat_count == 1
              assert card.title =~ UserPaths.collapse_home(target)
              assert card.title =~ "Could not confirm whether chat or scratch files moved"
              refute card.title =~ "was interrupted"

              if unresolved == :exhausted do
                send(replacement, :recover_folder)
                assert Call.call(replacement, :working_folder) == {:project, target}

                first_read
                |> ProjectMove.resync_pending_folder(id, task_supervisor: workers)
                |> await_restart_reconcile(id, replacement)
              else
                first_read
                |> ConversationWorkflow.open(id)
                |> await_restart_reconcile(id, replacement)
              end
          end

        assert recovered.agent_connection.pending_folder_resyncs == %{}
        assert recovered.agent_connection.early_exit_scratch_checks == %{}
        assert recovered.agent_connection.restart_pending_project_moves == %{}
        assert recovered.agent_connection.restart_reconcile_retries == %{}
        assert {:ok, %{project_root: ^target}} = Conversations.fetch(recovered, id)
        assert target in Project.known_projects(recovered.interaction.project_server)
        assert Project.root(recovered.interaction.project_server) == target
        assert recovered.shell_runtime.state.notice.message =~ "scratch files were not moved"
      end
    end

    test "failed watched scratch transfer for an earlier move is published immediately instead of deferred behind a later move's restart",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
      assert card_1.title =~ UserPaths.collapse_home(target_1)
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
      base_state = recovery_state(dir)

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
        start_move_session(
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
      assert card_a.title =~ UserPaths.collapse_home(canon_a)
      assert card_a.title =~ "scratch files were not moved"

      assert reconciled.shell_runtime.state.notice.message =~ UserPaths.collapse_home(target_b)

      assert reconciled.shell_runtime.state.notice.message =~
               "was interrupted when the chat session restarted"
    end

    test "stale restart reconcile result is ignored when the replacement session exits and records newer move recovery before the next restart",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
        start_move_session(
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
      assert card_2.title =~ UserPaths.collapse_home(canon_2)
      assert card_2.title =~ "scratch files were not moved"
    end

    test "deferred folder resync survives a failed subsequent move and retries when the replacement times out transiently",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
      workers = start_supervised!(Task.Supervisor)

      start_restart = fn name ->
        id = "session-worker-confirmed-#{name}"
        target = Path.join(dir, name)
        File.mkdir!(target)
        scratch = {:scratch, Path.join(dir, id)}
        old = start_recovery_peer(scratch)
        replacement = start_recovery_peer({:project, target}, :nil_always)

        {executing, attempt} =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, target, true)

        restarting =
          executing
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement,
            task_supervisor: workers,
            max_reconcile_retries: 0
          )

        {restarting, attempt, id, target, scratch, replacement}
      end

      {restarted, attempt_w, id, canon_w, scratch_w, new_w} = start_restart.("worker-first")
      ref_w = attempt_w.ref

      assert {:project_move_event, {:session_restarted_reconciled, ^id, ^new_w, nil, _, _, _, _}} =
               held_reconcile_nil = restart_result(restarted, id, new_w)

      # Worker completes scratch transfer cleanly while restart_pending_project_moves still exists.
      after_worker = move_result(restarted, attempt_w, id, canon_w, {:ok, canon_w, false, true})

      assert %{
               ^ref_w =>
                 {^id, _mon, ^scratch_w, ^canon_w,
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

      # Ordering 1: Returning nil once with awaiting_folder remaining still retries resync and confirms chat moved.
      assert after_exhaust.agent_connection.early_exit_scratch_checks == %{}
      assert after_exhaust.agent_connection.restart_pending_project_moves == %{}
      assert ProjectMove.pending_tool_moves(after_exhaust) == %{}

      assert {:awaiting_folder, ^ref_w, ^canon_w, {:ok, false, true}} =
               after_exhaust.agent_connection.pending_folder_resyncs[id]

      send(new_w, :recover_folder_once)
      assert Call.call(new_w, :status) == :idle

      resync_attempt_1 =
        after_exhaust
        |> ProjectMove.resync_pending_folder(id, task_supervisor: workers)
        |> await_restart_reconcile(id, new_w)

      assert {:awaiting_folder, ^ref_w, ^canon_w, {:ok, false, true}} =
               resync_attempt_1.agent_connection.pending_folder_resyncs[id]

      assert resync_attempt_1.agent_connection.restart_reconcile_retries[id] == 0

      resynced = await_restart_reconcile(resync_attempt_1, id, new_w)
      assert resynced.agent_connection.pending_folder_resyncs == %{}
      assert resynced.agent_connection.restart_reconcile_retries == %{}
      assert {:ok, %{project_root: ^canon_w}} = Conversations.fetch(resynced, id)
      assert Project.root(resynced.interaction.project_server) == canon_w
      assert resynced.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
               resynced.feedback.notifications
             ).items ==
               []

      # When the folder read exhausts first, a late worker result replaces the matching unresolved warning.
      {restarting_2, attempt_2, id_2, target_2, _scratch, new_2} = start_restart.("read-first")
      ref_2 = attempt_2.ref
      exhausted_2 = await_restart_reconcile(restarting_2, id_2, new_2)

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
      after_late_worker =
        move_result(with_unrelated, attempt_2, id_2, target_2, {:ok, target_2, false, true})

      assert after_late_worker.agent_connection.scratch_transfer_watches == %{}

      assert {:awaiting_folder, ^ref_2, ^target_2, {:ok, false, true}} =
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
      assert Call.call(new_2, :working_folder) == {:project, target_2}

      done_2 =
        after_late_worker
        |> ProjectMove.resync_pending_folder(id_2, task_supervisor: workers)
        |> await_restart_reconcile(id_2, new_2)

      assert done_2.agent_connection.pending_folder_resyncs[id_2] == nil
      assert {:ok, %{project_root: ^target_2}} = Conversations.fetch(done_2, id_2)
      assert Project.root(done_2.interaction.project_server) == target_2
      refute done_2.shell_runtime.state.notice.message =~ "could not be confirmed"
      assert done_2.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

      assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(done_2.feedback.notifications).items ==
               []
    end

    test "request-scoped unresolved failure card is retired on folder resync success and replaced cleanly by definitive outcome",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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

    test "async restart retry exhaustion and stranded queued move notices schedule a render without a pre-existing timer",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
      base_state = recovery_state(dir)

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
               "Could not confirm whether chat moved to #{UserPaths.collapse_home(target_a)}"

      assert title_a =~ "before the chat session ended"

      # A terminal stop warns about a pending scratch transfer until the matching worker result arrives.
      workers = start_supervised!(Task.Supervisor)

      for {name, phase, outcome} <- [
            {"exhausted-success", :exhausted, :success},
            {"exhausted-collision", :exhausted, :collision},
            {"folder-confirmed", :confirmed, :success},
            {"read-pending", :pending, :success}
          ] do
        id = "session-stop-" <> name
        target = Path.join(dir, name)
        File.mkdir!(target)
        scratch = {:scratch, Path.join(dir, name <> "-scratch")}
        old = start_recovery_peer(scratch)

        {executing, attempt} =
          base_state
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, target, true)

        mode =
          case phase do
            :exhausted -> :nil_always
            :confirmed -> false
            :pending -> :block_reconcile_read
          end

        replacement = start_recovery_peer({:project, target}, mode)

        restarting =
          executing
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement,
            task_supervisor: workers,
            max_reconcile_retries: 0
          )

        before_stop =
          if phase == :pending do
            assert_receive {:working_folder_blocked, _reader}
            restarting
          else
            await_restart_reconcile(restarting, id, replacement)
          end

        stopped =
          dispatch_editor_event(
            before_stop,
            {:minga_event, :agent_session_stopped,
             %SessionStoppedEvent{session_id: id, pid: replacement, reason: :normal}}
          )

        assert [%{title: title}] =
                 stopped_cards =
                 MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                   stopped.feedback.notifications
                 ).items

        case phase do
          :confirmed ->
            assert title =~ "Could not confirm scratch file transfer for"

          :exhausted ->
            assert title =~
                     "Could not confirm whether chat or scratch files moved to #{UserPaths.collapse_home(target)}"

            assert title =~ "before the chat session ended"

          :pending ->
            warning =
              "Could not confirm whether chat or scratch files moved to #{UserPaths.collapse_home(target)}"

            assert title =~ warning
            assert stopped.shell_runtime.state.notice.message =~ warning
        end

        stopped =
          if phase == :pending do
            token = Map.fetch!(restarting.agent_connection.restart_reconcile_tokens, id)
            send(replacement, :unblock_reconcile)

            assert_receive {:project_move_event,
                            {:session_restarted_reconciled, ^id, ^replacement, _, _, _, _, ^token}} =
                             stale_result

            after_stale = dispatch_editor_event(stopped, stale_result)

            assert MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                     after_stale.feedback.notifications
                   ).items ==
                     stopped_cards

            after_stale
          else
            stopped
          end

        {attempt, result} =
          case outcome do
            :success ->
              {attempt, {:ok, target, false, true}}

            :collision ->
              {Map.put(attempt, :committed_canonical, target),
               {:error, {:collision, Path.join(target, "proto.ex")}}}
          end

        settled =
          dispatch_editor_event(
            stopped,
            {:project_move_event, {:moved, attempt, id, target, :tool, result}}
          )

        cards =
          MingaEditor.RenderModel.UI.NotificationsBuilder.build(settled.feedback.notifications).items

        case outcome do
          :success ->
            assert cards == []
            assert settled.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"

          :collision ->
            assert [%{title: title, body: body}] = cards
            refute title =~ "Could not confirm"
            assert title =~ "Moved chat to"
            assert body =~ "already exists"
        end
      end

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
          stopped_a
          | feedback: %{
              stopped_a.feedback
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
               "Could not confirm whether chat moved to #{UserPaths.collapse_home(target_b5)}"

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
               "Move to #{UserPaths.collapse_home(target_b6)} did not complete"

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
               "Could not confirm whether chat moved to #{UserPaths.collapse_home(target_c)}"

      assert title_c =~ "before the chat session ended"
      assert title_c =~ "scratch files were not moved"
    end

    test "displacing a previous folder-only resync warning retires its unresolved card on replacement restart and direct success",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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

      assert first_card =~ UserPaths.collapse_home(target_1)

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

      refute replaced_card =~ UserPaths.collapse_home(target_1)
      assert replaced_card =~ UserPaths.collapse_home(target_2)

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

      assert card_3 =~ UserPaths.collapse_home(target_1)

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

    test "orders two outstanding watched moves across restarts at terminal stop in both arrival orders and reports stale chat-only outcomes accurately",
         %{tmp_dir: dir} do
      workers = start_supervised!(Task.Supervisor)

      run_two_watches_case = fn tag, move_a_files?, move_b_files?, finish_order ->
        id = "session-two-watches-" <> tag
        scratch_dir = Path.join(dir, tag <> "-scratch")
        File.mkdir!(scratch_dir)
        scratch = {:scratch, scratch_dir}
        old_pid = start_recovery_peer(scratch)
        mid_pid = start_recovery_peer(scratch)
        end_pid = start_recovery_peer(scratch)

        canon_a = Path.join(dir, tag <> "-a")
        canon_b = Path.join(dir, tag <> "-b")
        File.mkdir!(canon_a)
        File.mkdir!(canon_b)

        {in_flight_a, attempt_a} =
          recovery_state(dir)
          |> attach_session(id, old_pid)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old_pid, scratch, canon_a, move_a_files?)

        reconciled_a =
          in_flight_a
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old_pid, mid_pid))
          |> ProjectMove.session_restarted(id, old_pid, mid_pid, task_supervisor: workers)
          |> await_restart_reconcile(id, mid_pid)

        ref_a = attempt_a.ref
        assert [{^ref_a, _}] = Map.to_list(reconciled_a.agent_connection.scratch_transfer_watches)

        {in_flight_b, attempt_b} =
          track_execution(reconciled_a, id, mid_pid, scratch, canon_b, move_b_files?)

        reconciled_b =
          in_flight_b
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, mid_pid, end_pid))
          |> ProjectMove.session_restarted(id, mid_pid, end_pid, task_supervisor: workers)
          |> await_restart_reconcile(id, end_pid)

        assert map_size(reconciled_b.agent_connection.scratch_transfer_watches) == 2

        stopped =
          dispatch_editor_event(
            reconciled_b,
            {:minga_event, :agent_session_stopped,
             %SessionStoppedEvent{session_id: id, pid: end_pid, reason: :normal}}
          )

        assert [_, _] =
                 MingaEditor.RenderModel.UI.NotificationsBuilder.build(
                   stopped.feedback.notifications
                 ).items

        moved_a =
          {:project_move_event,
           {:moved, attempt_a, id, canon_a, :tool, {:ok, canon_a, false, move_a_files?}}}

        moved_b =
          {:project_move_event,
           {:moved, attempt_b, id, canon_b, :tool, {:ok, canon_b, false, move_b_files?}}}

        {first_result, second_result, first_root} =
          case finish_order do
            :a_then_b -> {moved_a, moved_b, canon_a}
            :b_then_a -> {moved_b, moved_a, canon_b}
          end

        first_done = dispatch_editor_event(stopped, first_result)
        assert {:ok, %{project_root: ^first_root}} = Conversations.fetch(first_done, id)

        second_done = dispatch_editor_event(first_done, second_result)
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
      assert first_1.shell_runtime.state.notice.message =~ UserPaths.collapse_home(canon_1a)

      assert second_1.shell_runtime.state.notice.message ==
               "Moved chat to #{UserPaths.collapse_home(canon_1b)}."

      # Order 2a: B arrives first (commits B), then A (move_files?: true) arrives stale.
      {canon_2a, canon_2b, first_2a, second_2a} =
        run_two_watches_case.("order2-scratch", true, false, :b_then_a)

      assert first_2a.shell_runtime.state.notice.message ==
               "Moved chat to #{UserPaths.collapse_home(canon_2b)}."

      assert second_2a.shell_runtime.state.notice.message ==
               "Moved scratch files to #{UserPaths.collapse_home(canon_2a)}; chat remains in #{UserPaths.collapse_home(canon_2b)}."

      refute second_2a.shell_runtime.state.notice.message =~ "Moved chat"

      # Order 2b: B arrives first (commits B), then A (move_files?: false, chat-only) arrives stale.
      {canon_3a, canon_3b, first_2b, second_2b} =
        run_two_watches_case.("order2-chatonly", false, true, :b_then_a)

      assert first_2b.shell_runtime.state.notice.message =~ "Moved chat and scratch files to"
      assert first_2b.shell_runtime.state.notice.message =~ UserPaths.collapse_home(canon_3b)

      assert second_2b.shell_runtime.state.notice.message ==
               "Earlier move to #{UserPaths.collapse_home(canon_3a)} finished after a newer move; chat remains in #{UserPaths.collapse_home(canon_3b)}."

      refute second_2b.shell_runtime.state.notice.message =~ "Moved chat"
      refute String.downcase(second_2b.shell_runtime.state.notice.message) =~ "scratch"
    end

    test "consumes restart reconcile sequence captured at start and preserves read authority when path matches cached root",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
               "Earlier move to #{UserPaths.collapse_home(canon_b)} finished after a newer move; chat remains in #{UserPaths.collapse_home(canon_a)}."

      # Newer watch_2 (seq_2 > reconcile_1_seq) finishes second: NOT outranked by reconcile_1, moves chat to canon_c!
      send(new_a, :unblock_cwf)
      after_new_2 = await_editor_move_event(after_old_1)
      assert {:ok, %{project_root: ^canon_c}} = Conversations.fetch(after_new_2, id)

      assert after_new_2.shell_runtime.state.notice.message ==
               "Moved chat to #{UserPaths.collapse_home(canon_c)}."
    end

    test "retires confirmed chat-only watch even after a newer rejected request displaced restart_pending_project_moves",
         %{tmp_dir: dir} do
      base_state = recovery_state(dir)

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
        start_move_session(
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

    test "reports the scratch outcome before folder resync and attributes it accurately after the folder is confirmed",
         %{tmp_dir: dir} do
      workers = start_supervised!(Task.Supervisor)
      target = Path.join(dir, "transfer-target")
      replacement_root = Path.join(dir, "replacement-root")
      File.mkdir!(target)
      File.mkdir!(replacement_root)

      for order <- [:success_before_read, :success_after_read, :collision_after_read] do
        id = "awaiting-#{order}"
        scratch = {:scratch, Path.join(dir, id)}
        old = start_recovery_peer(scratch)
        replacement = start_recovery_peer({:project, replacement_root}, :nil_always)

        {executing, attempt} =
          recovery_state(dir)
          |> attach_session(id, old)
          |> ConversationWorkflow.open(id)
          |> track_execution(id, old, scratch, target, true)

        restarting =
          executing
          |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, replacement))
          |> ProjectMove.session_restarted(id, old, replacement,
            task_supervisor: workers,
            max_reconcile_retries: 0
          )

        reconciliation = restart_result(restarting, id, replacement)

        assert {:project_move_event,
                {:session_restarted_reconciled, ^id, ^replacement, nil, _, _, _, _}} =
                 reconciliation

        ref = attempt.ref
        collision = {:collision, Path.join(target, "proto.ex")}

        {attempt, result, resync_outcome} =
          if order == :collision_after_read do
            {Map.put(attempt, :committed_canonical, target), {:error, collision},
             {:committed_with_error, collision}}
          else
            {attempt, {:ok, target, false, true}, {:ok, false, true}}
          end

        moved = {:project_move_event, {:moved, attempt, id, target, :tool, result}}

        unconfirmed =
          case order do
            :success_before_read ->
              restarting |> dispatch_editor_event(moved) |> dispatch_editor_event(reconciliation)

            _after_read ->
              restarting |> dispatch_editor_event(reconciliation) |> dispatch_editor_event(moved)
          end

        assert {:awaiting_folder, ^ref, ^target, ^resync_outcome} =
                 unconfirmed.agent_connection.pending_folder_resyncs[id]

        target_label = UserPaths.collapse_home(target)

        if order == :collision_after_read do
          assert [%{title: title}] = unconfirmed.feedback.notifications.items
          assert title =~ "waiting to confirm chat folder"
          refute title =~ "Moved chat"
        else
          assert unconfirmed.shell_runtime.state.notice.message ==
                   "Moved scratch files to #{target_label}; chat folder is still unconfirmed."
        end

        send(replacement, :recover_folder)
        assert Call.call(replacement, :working_folder) == {:project, replacement_root}

        done =
          unconfirmed
          |> ProjectMove.resync_pending_folder(id, task_supervisor: workers)
          |> await_restart_reconcile(id, replacement)

        assert done.agent_connection.pending_folder_resyncs == %{}
        assert {:ok, %{project_root: ^replacement_root}} = Conversations.fetch(done, id)
        folder_label = UserPaths.collapse_home(replacement_root)

        if order == :collision_after_read do
          assert [card] = done.feedback.notifications.items
          assert card.repeat_count == 1
          assert card.title =~ "Earlier move to #{target_label} could not move scratch files"
          assert card.title =~ "chat remains in #{folder_label}"
          assert card.body =~ "already exists"
          refute card.title =~ "Moved chat"
          refute card.title =~ "waiting to confirm chat folder"
        else
          assert done.feedback.notifications.items == []

          assert done.shell_runtime.state.notice.message ==
                   "Moved scratch files to #{target_label}; chat remains in #{folder_label}."
        end
      end
    end
  end
end
