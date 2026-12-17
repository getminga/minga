defmodule MingaAgent.RemoteSubagentWorktreeTest do
  use ExUnit.Case, async: false

  alias Minga.Git.System, as: GitSystem
  alias Minga.Test.HandledObserver
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent.{Handle, Launch}

  @moduletag :tmp_dir

  setup do
    _ = Supervisor.terminate_child(Minga.Services.Supervisor, SessionManager)
    {:ok, _pid} = Supervisor.restart_child(Minga.Services.Supervisor, SessionManager)

    on_exit(fn ->
      _ = Supervisor.terminate_child(Minga.Services.Supervisor, SessionManager)
      {:ok, _pid} = Supervisor.restart_child(Minga.Services.Supervisor, SessionManager)
    end)

    :ok
  end

  test "a prepared remote child is hidden and prompt admission opens only after exact activation",
       %{
         tmp_dir: dir
       } do
    repo = init_repo(dir)
    worktree_base = Path.join(dir, "worktrees")
    git!(repo, ["remote", "add", "origin", "git@github.com:jsmestad/minga-test.git"])

    caps = RemoteAPI.worker_capabilities(repo_roots: [repo])
    assert caps.draining? == false
    assert caps.schedulers_online >= 1
    assert :git in caps.toolchains
    assert [%{path: ^repo, remote_url: "github.com/jsmestad/minga-test"}] = caps.repos

    Minga.Events.subscribe(:background_subagent_started)

    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               repo_root: repo,
               worktree_base_dir: worktree_base,
               child_id: "agent-1",
               task: "Inspect repo in worktree",
               head_commit_fun: &GitSystem.head_commit/1,
               worktree_fun: &GitSystem.add_worktree/3,
               remove_worktree_fun: &GitSystem.remove_worktree/3,
               session_opts: [
                 provider: Minga.Test.StubProvider,
                 session_store_dir: Path.join(dir, "sessions"),
                 provider_opts: [project_root: repo]
               ]
             )

    on_exit(fn ->
      _ = RemoteAPI.stop_session(info.session_id, info.token)
      _ = Minga.Git.System.remove_worktree(repo, info.worktree_path, force: true)
    end)

    refute Enum.any?(SessionManager.list_background_subagents(nil), &(&1.pid == info.pid))
    child_pid = info.pid
    refute_received {:minga_event, :background_subagent_started, %{pid: ^child_pid}}

    assert File.dir?(info.worktree_path)
    assert String.starts_with?(info.branch, "minga/subagent/agent-1-")
    assert String.starts_with?(info.worktree_path, worktree_base)
    assert File.regular?(Path.join(info.worktree_path, "README.md"))

    refute Enum.any?(RemoteAPI.list_sessions(), &(&1.session_id == info.session_id))
    assert {:error, :not_found} = SessionManager.get_session(info.session_id)
    assert {:error, :not_found} = SessionManager.session_token(info.session_id)
    assert {:error, :not_found} = SessionManager.session_id_for_pid(info.pid)
    assert {:error, :session_id_in_use} = SessionManager.start_or_get_session(info.session_id, [])

    assert {:error, :not_found} =
             RemoteAPI.attach(info.session_id, info.token, self(), role: :driver)

    assert {:error, :not_found} =
             RemoteAPI.send_prompt(info.session_id, info.token, self(), "too soon")

    %{job_owner: nil, persistence: original_persistence} = :sys.get_state(info.pid)
    Session.add_system_message(info.pid, "provisional system message")
    send(info.pid, :save_session)
    send(info.pid, {:session_drain, :settle, self()})
    assert {:error, :child_not_active} = Session.send_prompt(info.pid, "too soon by pid")
    assert {:error, :child_not_active} = Session.broker_attach(info.pid, self(), :driver, true)
    assert {:error, :child_not_active} = Session.set_tool_trust(info.pid, "shell", :session)

    assert {:error, :child_not_active} =
             Session.remote_composer(
               info.pid,
               info.session_id,
               {self(), "not attached"},
               {:submit, 0, String.duplicate("a", 24), [], "too soon"}
             )

    assert {:error, :child_not_active} =
             Session.admit_job(info.pid, %{
               command: "pwd",
               cwd: repo,
               background?: true,
               timeout_secs: 5
             })

    assert {:error, :not_found} = SessionManager.stop_session_by_pid(info.pid)
    assert {:error, :not_found} = SessionManager.stop_session(info.session_id)

    assert %{job_owner: nil, persistence: ^original_persistence, drain_mode: nil} =
             :sys.get_state(info.pid)

    refute_received {:session_drain_state, _, _}

    {handle, tag, authority} = ready(receipt, info, "Inspect repo in worktree")
    assert {:error, :not_found} = SessionManager.get_session(info.session_id)
    assert {:error, :child_not_active} = Session.send_prompt(info.pid, "not finalized")

    :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}
    :ok = SessionManager.acknowledge_runner_child(receipt, authority, tag)

    assert %{job_owner: owner} = :sys.get_state(info.pid)
    assert is_pid(owner)

    assert Enum.any?(RemoteAPI.list_sessions(), &(&1.session_id == info.session_id))

    assert {:ok, _attachment} =
             RemoteAPI.attach(info.session_id, info.token, self(), role: :driver)

    assert :ok = RemoteAPI.send_prompt(info.session_id, info.token, self(), "accepted prompt")

    assert {:ok, {:replace, :changed, _snapshot, _counts}} =
             RemoteAPI.editor_transcript(info.session_id, info.token, info.pid, :snapshot)

    assert {:error, :unauthorized} =
             RemoteAPI.editor_transcript(info.session_id, "wrong-token", info.pid, :snapshot)

    assert {:ok, messages} = RemoteAPI.session_messages(info.session_id, info.token, info.pid)
    refute Enum.any?(messages, &(inspect(&1) =~ "provisional system message"))

    File.write!(Path.join(info.worktree_path, "user-change"), "keep this")
    monitor = Process.monitor(info.pid)
    Minga.Events.subscribe(:agent_session_stopped)
    assert :ok = RemoteAPI.stop_session(info.session_id, info.token)
    assert_receive {:DOWN, ^monitor, :process, ^child_pid, _reason}
    assert_receive {:minga_event, :agent_session_stopped, %{pid: ^child_pid}}
    assert File.read!(Path.join(info.worktree_path, "user-change")) == "keep this"
    assert String.trim(git!(repo, ["branch", "--list", info.branch])) != ""
  end

  test "provider notifications reach the transcript and event log only after publication",
       %{tmp_dir: dir} do
    log_name = :remote_child_provider_admission_test_log
    log = start_supervised!({EventLog, name: log_name, db_dir: dir})
    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               task: "provider notifications",
               worktree?: false,
               session_opts:
                 Keyword.merge(child_opts(dir), event_log_server: log_name, hooks_enabled?: false)
             )

    send(info.pid, {:agent_provider_event, %Event.SystemMessage{message: "before publication"}})

    send(
      info.pid,
      {:agent_provider_lifecycle_event, %Event.Error{message: "early provider error"}}
    )

    assert {:error, :child_not_active} = Session.messages(info.pid)

    activate(receipt, info, "provider notifications")
    initial_messages = Session.messages(info.pid)
    refute {:system, "before publication", :info} in initial_messages
    refute {:system, "early provider error", :error} in initial_messages

    send(info.pid, {:agent_provider_event, %Event.SystemMessage{message: "after publication"}})

    send(
      info.pid,
      {:agent_provider_lifecycle_event, %Event.Error{message: "published provider error"}}
    )

    assert Session.messages(info.pid) ==
             initial_messages ++
               [
                 {:system, "after publication", :info},
                 {:system, "published provider error", :error}
               ]

    assert :ok = EventLog.await_idle(log)
    assert {:ok, db} = EventLog.open_read_connection(db_dir: dir)

    try do
      assert {:ok, events} = EventLog.events_after(db, info.session_id, 0, 20)

      assert for(
               %{event_type: :system_message, payload: payload} <- events,
               do: payload["message"]
             ) ==
               ["after publication", "published provider error"]
    after
      EventLog.Store.close(db)
    end
  end

  test "retirement queued behind readiness keeps the persistent checkout private and discards it",
       %{tmp_dir: dir} do
    repo = init_repo(dir)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(Launch.new(self(), "agent-1", 1),
               task: "never accepted",
               repo_root: repo,
               worktree_base_dir: Path.join(dir, "worktrees"),
               session_opts: child_opts(repo),
               head_commit_fun: &GitSystem.head_commit/1,
               worktree_fun: &GitSystem.add_worktree/3,
               remove_worktree_fun: &GitSystem.remove_worktree/3
             )

    child = info.pid
    monitor = Process.monitor(child)
    Minga.Events.subscribe(:agent_session_stopped)
    assert File.dir?(info.worktree_path)

    # Readiness was issued before replacement, but neither it nor a prepare receipt publishes.
    {_, tag, authority} = ready(receipt, info, "never accepted")
    assert {:error, :not_found} = SessionManager.get_session(info.session_id)
    assert {:error, :child_not_active} = Session.send_prompt(child, "not accepted")
    assert :ok = SessionManager.retire_runner_child(receipt, authority)

    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, {:error, :retired_child}}
    assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
    refute_received {:minga_event, :agent_session_stopped, %{pid: ^child}}

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_launches, receipt.ref))
           )

    refute File.exists?(info.worktree_path)
    assert String.trim(git!(repo, ["branch", "--list", info.branch])) == ""
  end

  test "the broker can reconcile a publication after the child is gone and its acknowledgment was lost",
       %{tmp_dir: dir} do
    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               task: "published child",
               worktree?: false,
               session_opts: child_opts(dir)
             )

    {handle, tag, authority} = ready(receipt, info, "published child")
    assert :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}

    assert :ok = SessionManager.stop_session_by_pid(info.pid)

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_launches, receipt.ref))
           )

    assert :ok = SessionManager.reconcile_runner_child(receipt, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}

    assert :ok = SessionManager.acknowledge_runner_child(receipt, authority, tag)

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_publications, receipt.ref))
           )
  end

  test "a failed prepare does not discard an existing branch", %{tmp_dir: dir} do
    repo = init_repo(dir)
    owner = self()
    launch = Launch.new(owner, "agent-1", 1)
    worktrees = Path.join(dir, "worktrees")

    assert {:error, "git worktree add failed:" <> _reason} =
             RemoteAPI.prepare_remote_subagent(launch,
               task: "colliding branch",
               repo_root: repo,
               worktree_base_dir: worktrees,
               session_opts: child_opts(repo),
               head_commit_fun: &GitSystem.head_commit/1,
               worktree_fun: fn root, path, opts ->
                 branch = Keyword.fetch!(opts, :branch)
                 git!(root, ["branch", branch])
                 send(owner, {:existing_branch, branch})
                 GitSystem.add_worktree(root, path, opts)
               end,
               remove_worktree_fun: &GitSystem.remove_worktree/3
             )

    assert_receive {:existing_branch, branch}

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_launches, launch.ref))
           )

    assert String.trim(git!(repo, ["branch", "--list", branch])) == branch
    assert File.ls!(worktrees) == []
  end

  test "discard leaves a checkout on a different branch intact", %{tmp_dir: dir} do
    repo = init_repo(dir)
    path = Path.join(dir, "checkout")
    assert {:ok, ^path} = GitSystem.add_worktree(repo, path, branch: "foreign-child")
    File.write!(Path.join(path, "local-edit"), "keep")
    git!(repo, ["branch", "provisional-child"])
    tip = git_oid(repo, "HEAD")

    assert {:error, "worktree is not on the owned branch"} =
             GitSystem.remove_worktree(repo, path, owned_branch: {"provisional-child", tip, true})

    assert File.read!(Path.join(path, "local-edit")) == "keep"

    assert String.trim(git!(repo, ["branch", "--list", "provisional-child"])) ==
             "provisional-child"
  end

  test "discard finishes branch cleanup after a prior removal of the checkout", %{tmp_dir: dir} do
    repo = init_repo(dir)
    path = Path.join(dir, "checkout")

    assert {:ok, ^path} = GitSystem.add_worktree(repo, path, branch: "owned-child")
    tip = git_oid(path, "HEAD")
    assert :ok = GitSystem.remove_worktree(repo, path, force: false)
    assert :ok = GitSystem.remove_worktree(repo, path, owned_branch: {"owned-child", tip, true})
    assert :ok = GitSystem.remove_worktree(repo, path, owned_branch: {"owned-child", tip, true})
    assert String.trim(git!(repo, ["branch", "--list", "owned-child"])) == ""
  end

  test "broker retirement discards an unchanged branch even after root HEAD diverges", %{
    tmp_dir: dir
  } do
    repo = init_repo(dir)
    base = git_oid(repo, "HEAD")
    {receipt, info} = prepare_real_child(repo, dir)

    git!(repo, ["checkout", "--orphan", "unrelated-history"])
    git!(repo, ["commit", "-q", "--allow-empty", "-m", "unrelated root"])
    assert git_oid(repo, "HEAD") != base
    assert git_oid(repo, info.branch) == base

    retire_real_child(receipt, info)
    assert String.trim(git!(repo, ["branch", "--list", info.branch])) == ""
  end

  test "broker retirement leaves the advanced branch intact and finishes cleanup", %{tmp_dir: dir} do
    repo = init_repo(dir)
    {receipt, info} = prepare_real_child(repo, dir)

    git!(info.worktree_path, ["commit", "-q", "--allow-empty", "-m", "keep this commit"])
    advanced = git_oid(info.worktree_path, "HEAD")
    # A merge makes using Git's ordinary merged-branch deletion unsafe for this case too.
    git!(repo, ["merge", "-q", "--ff-only", info.branch])

    retire_real_child(receipt, info)
    assert git_oid(repo, info.branch) == advanced
  end

  defp prepare_real_child(repo, dir) do
    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(Launch.new(self(), "agent-1", 1),
               task: "private recurring Git cleanup",
               repo_root: repo,
               worktree_base_dir: Path.join(dir, "worktrees"),
               session_opts: child_opts(repo),
               head_commit_fun: &GitSystem.head_commit/1,
               worktree_fun: &GitSystem.add_worktree/3,
               remove_worktree_fun: &GitSystem.remove_worktree/3
             )

    {receipt, info}
  end

  defp retire_real_child(receipt, info) do
    {_, _tag, authority} = ready(receipt, info, "retire Git checkout")
    :ok = SessionManager.retire_runner_child(receipt, authority)

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_launches, receipt.ref))
           )

    refute File.exists?(info.worktree_path)
  end

  defp git_oid(path, revision), do: path |> git!(["rev-parse", revision]) |> String.trim()

  test "an expired prepare with a lost reply is reaped while its runner can use a new attempt",
       %{tmp_dir: dir} do
    launch = Launch.new(self(), "agent-1", 1)
    {opts, allocate} = gated_checkout(dir)
    {rpc, monitor} = spawn_monitor(fn -> RemoteAPI.prepare_remote_subagent(launch, opts) end)
    assert_receive {^allocate, worker, path, branch}
    Process.exit(rpc, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^rpc, :killed}
    send(worker, allocate)

    private_pid =
      HandledObserver.await(SessionManager, fn state ->
        case Map.get(state.runner_launches, launch.ref) do
          %{phase: :prepared, receipt: %{child: child}} -> child
          _pending -> nil
        end
      end)

    fallback = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(fallback,
               worktree?: false,
               task: "fallback",
               session_opts: child_opts(dir)
             )

    activate(receipt, info, "fallback")
    ref = Process.monitor(private_pid)
    token = :sys.get_state(SessionManager).runner_launches[launch.ref].timer_token
    send(SessionManager, {:runner_prepare_expired, launch.ref, token})
    assert %{phase: :prepared} = :sys.get_state(SessionManager).runner_launches[launch.ref]
    expire_prepare(launch)

    assert_receive {:DOWN, ^ref, :process, ^private_pid, _reason}
    assert_receive {:discarded_checkout, ^path, ^branch}
    assert {:ok, pid} = SessionManager.get_session(info.session_id)
    assert pid == info.pid
    refute File.exists?(path)
  end

  test "runner loss during worktree creation keeps the broker responsible for failed cleanup",
       %{tmp_dir: dir} do
    {opts, allocate} = gated_checkout(dir, fail_cleanup?: true)
    test_pid = self()

    {runner, monitor} =
      spawn_monitor(fn ->
        launch = Launch.new(test_pid, "agent-1", 1)
        send(test_pid, {:launch_owner, launch.ref})
        RemoteAPI.prepare_remote_subagent(launch, opts)
      end)

    assert_receive {:launch_owner, launch_ref}
    assert_receive {^allocate, worker, path, branch}
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    send(worker, allocate)

    assert_receive {:discard_failed, ^path, ^branch, cleanup}
    assert File.dir?(path)
    assert [] = RemoteAPI.list_sessions()

    send(cleanup, :fail_cleanup)
    assert_receive {:discarded_checkout, ^path, ^branch}
    refute File.exists?(path)

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.runner_launches, launch_ref))
           )
  end

  test "broker drain waits for a private checkout still being provisioned", %{tmp_dir: dir} do
    owner = self()
    launch = Launch.new(owner, "agent-1", 1)
    {opts, allocate} = gated_checkout(dir)
    prepare = Task.async(fn -> RemoteAPI.prepare_remote_subagent(launch, opts) end)
    assert_receive {^allocate, worker, path, branch}
    File.mkdir_p!(path)

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, {:drained, File.exists?(path)}) end)

    assert {:error, :retired_child} = Task.await(prepare, wait_timeout())
    send(worker, allocate)
    assert_receive {:discarded_checkout, ^path, ^branch}
    assert_receive {:drained, false}
    refute_received {:drained, true}
  end

  test "a broker stop request terminates the child even when its reply is never consumed",
       %{tmp_dir: dir} do
    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               worktree?: false,
               task: "retire",
               session_opts: child_opts(dir)
             )

    activate(receipt, info, "retire")
    pid = info.pid
    child_ref = Process.monitor(pid)

    stop =
      Task.async(fn ->
        :gen_server.send_request(SessionManager, {:stop_session, info.session_id})
        :ok
      end)

    assert :ok = Task.await(stop, wait_timeout())
    assert_receive {:DOWN, ^child_ref, :process, ^pid, _reason}
    assert {:error, :not_found} = SessionManager.get_session(info.session_id)
  end

  test "a crashed runner-owned child is not restarted even while the runner remains alive",
       %{tmp_dir: dir} do
    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               worktree?: false,
               task: "crash",
               session_opts: child_opts(dir)
             )

    activate(receipt, info, "crash")
    Minga.Events.subscribe(:agent_session_restarted)
    Process.exit(info.pid, :kill)

    assert HandledObserver.await(
             SessionManager,
             &(not Map.has_key?(&1.sessions, info.session_id))
           )

    assert {:error, :not_found} = SessionManager.get_session(info.session_id)
    id = info.session_id
    refute_received {:minga_event, :agent_session_restarted, %{session_id: ^id}}
  end

  test "the legacy remote start still publishes a child id", %{tmp_dir: dir} do
    Minga.Events.subscribe(:background_subagent_started)

    assert {:ok, info} =
             RemoteAPI.start_remote_subagent(
               worktree?: false,
               child_id: "legacy-child",
               task: "legacy remote launch",
               session_opts: [
                 provider: Minga.Test.StubProvider,
                 session_store_dir: Path.join(dir, "sessions"),
                 provider_opts: [project_root: dir]
               ]
             )

    child_pid = info.pid

    assert_receive {:minga_event, :background_subagent_started,
                    %{pid: ^child_pid, child_id: "legacy-child"}}

    assert [%{pid: ^child_pid}] = SessionManager.list_background_subagents(nil)
    assert :ok = RemoteAPI.stop_session(info.session_id, info.token)
  end

  test "start_remote_subagent cleans up worktree and branch when session option building fails",
       %{
         tmp_dir: dir
       } do
    repo = Path.join(dir, "repo-fail")
    worktree_base = Path.join(dir, "worktrees-fail")
    File.mkdir_p!(repo)
    File.mkdir_p!(worktree_base)

    git!(repo, ["init", "-q"])
    git!(repo, ["config", "user.email", "test@minga.dev"])
    git!(repo, ["config", "user.name", "Minga Test"])
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "README.md"])
    git!(repo, ["commit", "-q", "-m", "init"])

    bad_context =
      MingaAgent.SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "missing",
        provider_id: "nonexistent-provider-id",
        provider_source: {:extension, :missing_ext}
      )

    assert {:error, {:provider_resolution_failed, _reason}} =
             RemoteAPI.start_remote_subagent(
               repo_root: repo,
               worktree_base_dir: worktree_base,
               child_id: "agent-fail",
               task: "Should clean up worktree on opts failure",
               parent_context: bad_context,
               worktree_fun: &Minga.Git.System.add_worktree/3,
               remove_worktree_fun: fn root, wt, opts ->
                 Minga.Git.System.remove_worktree(root, wt, opts)
               end
             )

    assert File.ls!(worktree_base) == []
    assert String.trim(git!(repo, ["branch", "--list", "minga/subagent/*"])) == ""
  end

  defp activate(receipt, info, task) do
    {handle, tag, authority} = ready(receipt, info, task)
    :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}
    :ok = SessionManager.acknowledge_runner_child(receipt, authority, tag)
  end

  defp ready(receipt, info, task) do
    handle =
      Handle.new(
        session_id: info.session_id,
        pid: info.pid,
        parent_pid: self(),
        parent_session_id: "parent",
        child_id: receipt.child_id,
        task: task
      )

    tag = make_ref()
    :ok = SessionManager.ready_runner_child(receipt, handle, tag)
    assert_receive {:runner_child_ready, ^receipt, ^tag, {:ok, authority}}
    {handle, tag, authority}
  end

  defp expire_prepare(launch) do
    state =
      :sys.replace_state(SessionManager, fn state ->
        put_in(state.runner_launches[launch.ref].deadline, System.monotonic_time(:millisecond))
      end)

    send(
      SessionManager,
      {:runner_prepare_expired, launch.ref, state.runner_launches[launch.ref].timer_token}
    )
  end

  defp gated_checkout(dir, opts \\ []) do
    repo = init_repo(dir)
    owner = self()
    allocate = make_ref()
    failures = :atomics.new(1, [])

    checkout_opts = [
      repo_root: repo,
      worktree_base_dir: Path.join(dir, "provisional"),
      task: "prepare remotely",
      session_opts: child_opts(dir),
      head_commit_fun: &GitSystem.head_commit/1,
      worktree_fun: fn _root, path, git_opts ->
        send(owner, {allocate, self(), path, Keyword.fetch!(git_opts, :branch)})

        receive do
          ^allocate -> File.mkdir_p!(path)
        after
          wait_timeout() -> raise "checkout gate not released"
        end

        {:ok, path}
      end,
      remove_worktree_fun: fn _root, path, remove_opts ->
        branch = Keyword.fetch!(remove_opts, :branch)

        if Keyword.get(opts, :fail_cleanup?, false) and :atomics.add_get(failures, 1, 1) == 1 do
          send(owner, {:discard_failed, path, branch, self()})

          receive do
            :fail_cleanup -> {:error, :worktree_busy}
          after
            wait_timeout() -> raise "cleanup gate not released"
          end
        else
          File.rm_rf!(path)
          send(owner, {:discarded_checkout, path, branch})
          :ok
        end
      end
    ]

    {checkout_opts, allocate}
  end

  defp child_opts(dir),
    do: [
      provider: Minga.Test.StubProvider,
      session_store_dir: dir,
      provider_opts: [project_root: dir]
    ]

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp init_repo(dir) do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q"])
    git!(repo, ["config", "user.email", "test@minga.dev"])
    git!(repo, ["config", "user.name", "Minga Test"])
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "README.md"])
    git!(repo, ["commit", "-q", "-m", "init"])
    repo
  end

  defp git!(cwd, args) do
    env = [
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_SYSTEM", "/dev/null"}
    ]

    {out, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
    out
  end
end
