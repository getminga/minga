defmodule Minga.Test.ProjectMoveSessionGate do
  @moduledoc "A controllable Session protocol peer for move reply ordering and restart tests."

  import Minga.Test.ProjectMoveFixture, only: [normalize_blocking_cwf: 1, run_before_commit: 1]

  @spec blocking_session_loop(pid(), MingaAgent.WorkingFolder.t(), boolean() | atom()) :: :ok
  def blocking_session_loop(owner, folder, mode) do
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
end
