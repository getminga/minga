defmodule MingaEditor.Agent.ProjectMoveScratchTransferTest do
  # These cases exercise native metadata and staged filesystem publication.
  use ExUnit.Case, async: false

  import Minga.Test.ProjectMoveFixture,
    only: [attach_session: 3, await_event: 1, make_state: 1, start_session: 1]

  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project

  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.State, as: EditorState

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  describe "atomic scratch transfer guarantees (#6119)" do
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
      assert {:ok, ^canonical_target} = Minga.Git.System.root_for(canonical_target)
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

  test "moving scratch files into a pre-existing untrusted project never trusts it", %{
    tmp_dir: dir
  } do
    session_id = "session-move-untrusted-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    File.mkdir_p!(scratch_dir)
    File.write!(Path.join(scratch_dir, "notes.md"), "draft notes\n")

    store = Path.join(dir, "trusted-projects.json")
    target_dir = Path.join(dir, "untrusted-repo")
    File.mkdir_p!(Path.join(target_dir, ".git"))
    File.write!(Path.join(target_dir, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
    File.write!(Path.join(target_dir, "AGENTS.md"), "Untrusted project instructions\n")
    {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

    session =
      start_session(
        session_id: session_id,
        consent_store: store,
        provider_opts: [working_folder: scratch, project_root: scratch_dir, consent_store: store]
      )

    clean_context = %{
      displayed_pending?: false,
      buffers: [],
      events_registry: Minga.Events.default_registry(),
      acquire_opts: [swap_dir: nil]
    }

    assert {:untrusted, :never_trusted, _} =
             Minga.Project.Consent.check(canon_target, store_path: store)

    assert {:ok, ^canon_target, false, true} =
             ProjectMove.execute_move_io(
               session,
               scratch,
               {:existing, canon_target},
               true,
               session_id: session_id,
               review_context: clean_context,
               consent_store: store
             )

    assert File.read!(Path.join(canon_target, "notes.md")) == "draft notes\n"

    assert {:untrusted, :never_trusted, _} =
             Minga.Project.Consent.check(canon_target, store_path: store)

    refute Minga.Project.Consent.trusted?(canon_target, store_path: store)
  end

  test "moving scratch containing project config or instructions into an empty destination never auto-trusts it",
       %{tmp_dir: dir} do
    session_id = "session-move-scratch-config-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    File.mkdir_p!(scratch_dir)
    File.write!(Path.join(scratch_dir, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
    File.write!(Path.join(scratch_dir, "AGENTS.md"), "Moved instructions\n")

    store = Path.join(dir, "trusted-projects.json")
    target_dir = Path.join(dir, "empty-repo")
    File.mkdir_p!(Path.join(target_dir, ".git"))
    {:ok, canon_target} = Minga.Project.Root.canonical_path(target_dir)

    session =
      start_session(
        session_id: session_id,
        consent_store: store,
        provider_opts: [working_folder: scratch, project_root: scratch_dir, consent_store: store]
      )

    clean_context = %{
      displayed_pending?: false,
      buffers: [],
      events_registry: Minga.Events.default_registry(),
      acquire_opts: [swap_dir: nil]
    }

    assert {:ok, :empty, _} = Minga.Project.Consent.check(canon_target, store_path: store)

    assert {:ok, ^canon_target, false, true} =
             ProjectMove.execute_move_io(
               session,
               scratch,
               {:existing, canon_target},
               true,
               session_id: session_id,
               review_context: clean_context,
               consent_store: store
             )

    assert File.exists?(Path.join(canon_target, ".minga.exs"))
    assert File.exists?(Path.join(canon_target, "AGENTS.md"))

    assert {:untrusted, :never_trusted, _} =
             Minga.Project.Consent.check(canon_target, store_path: store)

    refute Minga.Project.Consent.trusted?(canon_target, store_path: store)
  end
end
