defmodule MingaEditor.Agent.ProjectMoveRestartRecoveryTest do
  # Restart may resume a real scratch transfer, including the native filesystem copy.
  use ExUnit.Case, async: false

  import Minga.Test.ProjectMoveFixture
  import Minga.Test.ProjectMoveSessionGate, only: [blocking_session_loop: 3]

  alias Minga.Project
  alias MingaAgent.Session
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

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  describe "move restart recovery" do
    test "retains approval when preparation sees a dead session before restart or stop arrives",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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

    test "retains a persistent failure card for a watched scratch failure when a replacement succeeds after restart",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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

    test "reports unmoved scratch files when a new approval or folder update arrives before early-exit restart reconciliation",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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

    test "restart reconcile retries timed-out folder reads without a folder-change event and reports unresolved outcomes on exhaustion or task-start failure",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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

    test "deferred folder resync survives a failed subsequent move and retries when the replacement times out transiently",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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

    test "orders two outstanding watched moves across restarts at terminal stop in both arrival orders and reports stale chat-only outcomes accurately",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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

    test "consumes restart reconcile sequence captured at start and preserves read authority when path matches cached root",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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

    test "retires confirmed chat-only watch even after a newer rejected request displaced restart_pending_project_moves",
         %{tmp_dir: dir} do
      base_state = make_state(dir)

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
      base_state = make_state(dir)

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
  end
end
