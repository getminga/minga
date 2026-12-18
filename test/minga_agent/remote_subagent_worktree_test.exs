defmodule MingaAgent.RemoteSubagentWorktreeTest do
  use ExUnit.Case, async: false

  alias Minga.Git.System, as: GitSystem
  alias Minga.Test.HandledObserver
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.Provider.{Status, StatusChangedEvent}
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Session.{ProviderLifecycle, SubscriberLifecycle}
  alias MingaAgent.SessionStore
  alias MingaAgent.Subagent.{Handle, Launch, LaunchCustody}
  alias MingaAgent.Tools.Git, as: GitTools
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell
  alias MingaAgent.Tools.Shell.Operation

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

    assert {:preserved, :not_owned} =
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

  defp prepare_real_child(repo, dir, remove_worktree \\ &GitSystem.remove_worktree/3) do
    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(Launch.new(self(), "agent-1", 1),
               task: "private recurring Git cleanup",
               repo_root: repo,
               worktree_base_dir: Path.join(dir, "worktrees"),
               session_opts: child_opts(repo),
               head_commit_fun: &GitSystem.head_commit/1,
               worktree_fun: &GitSystem.add_worktree/3,
               remove_worktree_fun: remove_worktree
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

  test "broker drain preserves dirty and ignored files in provisional checkouts", %{tmp_dir: dir} do
    repo = init_repo(dir)
    owner = self()
    {_receipt, info} = prepare_real_child(repo, dir)
    edited = Path.join(info.worktree_path, "dirty-local-edit")
    File.write!(edited, "recover me")
    excludes = Path.join(dir, "worktree-excludes")
    File.write!(excludes, "quiet-cache\n")
    git!(repo, ["config", "core.excludesFile", excludes])
    {_receipt, other} = prepare_real_child(repo, dir)
    ignored = Path.join(other.worktree_path, "quiet-cache")
    File.write!(ignored, "ignored but valuable")
    assert git!(other.worktree_path, ["status", "--porcelain"]) == ""

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :drained_dirty_worktree) end)

    assert_receive :drained_dirty_worktree
    assert File.read!(edited) == "recover me"
    assert File.read!(ignored) == "ignored but valuable"
    assert git_oid(repo, info.branch) == git_oid(repo, "HEAD")
    assert git_oid(repo, other.branch) == git_oid(repo, "HEAD")
  end

  test "a locked clean private worktree is preserved and does not block drain", %{tmp_dir: dir} do
    owner = self()
    repo = init_repo(dir)
    {_receipt, info} = prepare_real_child(repo, dir)
    git!(repo, ["worktree", "lock", "--reason", "retain for operator", info.worktree_path])

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :locked_checkout_drained) end)

    assert_receive :locked_checkout_drained
    assert File.dir?(info.worktree_path)
    assert git_oid(repo, info.branch) == git_oid(repo, "HEAD")
  end

  test "a temporarily unavailable checkout inspection is retried rather than treating it as preserved",
       %{tmp_dir: dir} do
    owner = self()
    repo = init_repo(dir)

    {_receipt, info} =
      prepare_real_child(repo, dir, fn root, checkout, opts ->
        result = GitSystem.remove_worktree(root, checkout, opts)
        send(owner, {:checkout_inspected, result})
        result
      end)

    gitfile = Path.join(info.worktree_path, ".git")
    registration = File.read!(gitfile)
    File.write!(gitfile, "temporary invalid worktree pointer")

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :inspected_checkout_drained) end)

    assert_receive {:checkout_inspected, {:error, "git worktree status failed:" <> _}}
    refute_received :inspected_checkout_drained
    File.write!(gitfile, registration)
    assert_receive {:checkout_inspected, :ok}
    assert_receive :inspected_checkout_drained
    refute File.exists?(info.worktree_path)
  end

  test "a missing but still registered checkout does not block drain", %{tmp_dir: dir} do
    owner = self()
    repo = init_repo(dir)
    {_receipt, info} = prepare_real_child(repo, dir)
    File.rm_rf!(info.worktree_path)

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :missing_checkout_drained) end)

    assert_receive :missing_checkout_drained
    assert git_oid(repo, info.branch) == git_oid(repo, "HEAD")
  end

  test "a clean checkout with an initialized submodule is preserved without blocking drain", %{
    tmp_dir: dir
  } do
    owner = self()
    repo = init_repo(dir)
    library = init_repo(Path.join(dir, "library"))
    git!(repo, ["-c", "protocol.file.allow=always", "submodule", "add", library, "component"])
    git!(repo, ["commit", "-qm", "Add submodule"])
    {_receipt, info} = prepare_real_child(repo, dir)

    git!(info.worktree_path, ["-c", "protocol.file.allow=always", "submodule", "update", "--init"])

    assert git!(info.worktree_path, ["status", "--porcelain", "--ignore-submodules=none"]) == ""

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :submodule_checkout_drained) end)

    assert_receive :submodule_checkout_drained
    assert File.read!(Path.join(info.worktree_path, "component/README.md")) == "hello\n"
    assert git_oid(repo, info.branch) == git_oid(repo, "HEAD")
  end

  test "a private child neither starts an idle reclaim nor persists an unregister notification",
       %{tmp_dir: dir} do
    launch = Launch.new(self(), "agent-1", 1)

    assert {:ok, receipt, info} =
             RemoteAPI.prepare_remote_subagent(launch,
               task: "private without history",
               worktree?: false,
               session_opts:
                 Keyword.merge(child_opts(dir), idle_gc_timeout_ms: 60_000, persist?: true)
             )

    child_state = :sys.get_state(info.pid)
    assert is_nil(SubscriberLifecycle.reclaim_timer(child_state.subscriber_lifecycle))

    event = %StatusChangedEvent{
      provider_id: child_state.provider.id,
      display_name: "Private provider",
      status: %Status{availability: {:unavailable, :unregistered, "Choose a provider"}}
    }

    send(info.pid, {:minga_event, :agent_provider_status_changed, event})
    after_unregister = :sys.get_state(info.pid)
    assert after_unregister.transcript == child_state.transcript
    assert after_unregister.connection == child_state.connection

    {_, _tag, authority} = ready(receipt, info, "private without history")
    child = info.pid
    ref = Process.monitor(child)
    assert :ok = SessionManager.retire_runner_child(receipt, authority)
    assert_receive {:DOWN, ^ref, :process, ^child, _reason}

    refute File.exists?(Path.join(SessionStore.sessions_dir(dir), "#{info.session_id}.json"))
  end

  test "custody and the in-flight checkout worker survive a Project cascade", %{
    tmp_dir: dir
  } do
    owner = self()
    broker = Process.whereis(SessionManager)
    custody = Process.whereis(LaunchCustody)
    tasks = Process.whereis(Minga.Eval.TaskSupervisor)
    sessions = Process.whereis(MingaAgent.Supervisor)
    hosted = Process.whereis(MingaAgent.Subagent.SessionSupervisor)
    runners = Process.whereis(MingaAgent.Subagent.RunnerSupervisor)
    project = Process.whereis(Minga.Project)
    launch = Launch.new(owner, "agent-1", 1)
    {opts, allocate} = gated_checkout(dir)

    prepare =
      Task.async(fn ->
        prepare_from_broker(launch, Keyword.put(opts, :session_manager, broker))
      end)

    assert_receive {^allocate, worker, path, branch}
    old_broker = Process.monitor(broker)
    Process.exit(project, :kill)
    assert_receive {:DOWN, ^old_broker, :process, ^broker, _reason}
    replacement = await_replacement_broker(broker)

    assert Process.whereis(LaunchCustody) == custody
    assert Process.whereis(Minga.Eval.TaskSupervisor) == tasks
    assert Process.whereis(MingaAgent.Supervisor) == sessions
    assert Process.whereis(MingaAgent.Subagent.SessionSupervisor) == hosted
    assert Process.whereis(MingaAgent.Subagent.RunnerSupervisor) == runners
    assert Process.alive?(worker)
    assert {:error, :broker_exited} = Task.await(prepare, wait_timeout())

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(replacement,
               stop_fun: fn -> send(owner, {:old_prepare_drained, File.exists?(path)}) end
             )

    refute_received {:old_prepare_drained, _}
    send(worker, allocate)
    assert_receive {:discarded_checkout, ^path, ^branch}
    assert_receive {:old_prepare_drained, false}
  end

  test "custody retires a child created before its failed broker receives the handle", %{
    tmp_dir: dir
  } do
    owner = self()
    real_sessions = start_supervised!(DynamicSupervisor)
    proxy = spawn_link(fn -> hold_session_start(real_sessions, owner) end)

    broker =
      start_supervised!(
        {SessionManager, name: :private_creation_broker, hosted_session_supervisor: proxy},
        restart: :temporary
      )

    launch = Launch.new(owner, "agent-1", 1)
    {opts, allocate} = gated_checkout(dir)

    prepare =
      Task.async(fn ->
        prepare_from_broker(launch, Keyword.put(opts, :session_manager, broker))
      end)

    assert_receive {^allocate, worker, path, branch}
    send(worker, allocate)
    assert_receive {:custody_child_created, child}
    child_ref = Process.monitor(child)

    try do
      ref = Process.monitor(broker)
      Process.exit(broker, :kill)
      assert_receive {:DOWN, ^ref, :process, ^broker, :killed}
      assert {:error, :broker_exited} = Task.await(prepare, wait_timeout())
      assert {:error, :child_not_active} = Session.send_prompt(child, "not published")

      replacement =
        start_supervised!(
          {SessionManager, name: :replacement_creation_broker, hosted_session_supervisor: proxy},
          id: :replacement_creation_broker,
          restart: :temporary
        )

      assert [] = SessionManager.list_background_subagents(replacement, nil)
    after
      send(proxy, :return_child)
    end

    assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}
    assert_receive {:discarded_checkout, ^path, ^branch}
    refute File.exists?(path)
  end

  test "held hosted startup does not block ordinary starts, reads, expiry, or drain", %{
    tmp_dir: dir
  } do
    owner = self()
    real_sessions = start_supervised!(DynamicSupervisor)
    proxy = spawn_link(fn -> hold_session_start(real_sessions, owner) end)

    broker =
      start_supervised!(
        {SessionManager, name: :expiry_creation_broker, hosted_session_supervisor: proxy}
      )

    launch = Launch.new(self(), "agent-1", 1)
    {opts, allocate} = gated_checkout(dir)

    prepare =
      Task.async(fn ->
        prepare_from_broker(launch, Keyword.put(opts, :session_manager, broker))
      end)

    assert_receive {^allocate, worker, path, branch}
    send(worker, allocate)
    assert_receive {:custody_child_created, child}
    child_ref = Process.monitor(child)

    try do
      assert {:ok, ordinary_id, ordinary} = SessionManager.start_session(broker, child_opts(dir))
      assert {:ok, ^ordinary} = SessionManager.get_session(broker, ordinary_id)
      assert [] = SessionManager.list_background_subagents(broker, nil)
      assert {:error, :child_not_active} = Session.send_prompt(child, "too early")

      state =
        :sys.replace_state(broker, fn state ->
          put_in(
            state.runner_launches[launch.ref].deadline,
            System.monotonic_time(:millisecond) - 1
          )
        end)

      %{timer_token: token} = state.runner_launches[launch.ref]
      send(broker, {:runner_prepare_expired, launch.ref, token})
      assert {:error, :retired_child} = Task.await(prepare, wait_timeout())
      assert {:error, :child_not_active} = Session.send_prompt(child, "too late")

      assert {:ok, %{draining?: true}} =
               SessionManager.drain(broker, stop_fun: fn -> send(owner, :held_start_drained) end)

      assert SessionManager.draining?(broker)
      refute_received :held_start_drained
    after
      send(proxy, :return_child)
    end

    assert_receive {:DOWN, ^child_ref, :process, ^child, _}
    assert_receive {:discarded_checkout, ^path, ^branch}
    assert_receive :held_start_drained
  end

  test "after a writer settles, retry can change another pending Session's drain mode", %{
    tmp_dir: dir
  } do
    owner = self()
    repo = init_repo(dir)
    {_receipt, info} = published_real_child(repo, dir)
    child_ref = Process.monitor(info.pid)
    register = shell_writer(info.pid)
    manager = Process.whereis(SessionManager)
    assert {:ok, other_id, other} = SessionManager.start_session(child_opts(dir))

    worker =
      Task.Supervisor.async_nolink(Minga.Eval.TaskSupervisor, fn ->
        {:ok, port} =
          Operation.open(["printf 'ready\\n'; IFS= read -r ignored"], info.worktree_path, [], [],
            input?: true,
            deadline: System.monotonic_time(:millisecond) + wait_timeout(),
            register_group: register
          )

        receive do
          {^port, {:data, "ready\n"}} ->
            {:os_pid, helper_pid} = Port.info(port, :os_pid)
            send(owner, {:writer_ready, helper_pid})
        end

        receive do: (:finish -> :ok)
      end)

    assert_receive {:writer_ready, helper_pid}
    # Hold this test's exact helper so logical cancellation and the real group exit
    # are separate observations even on a heavily loaded runner.
    :ok = :sys.suspend(other)

    on_exit(fn ->
      if Process.alive?(other), do: :sys.resume(other)
    end)

    signal_helper!("STOP", helper_pid)

    try do
      Process.exit(worker.pid, :kill)
      assert {:exit, :killed} = Task.yield(worker, wait_timeout())
      failure = make_ref()

      assert {:ok, %{draining?: true}} =
               SessionManager.drain(
                 stop_fun: fn -> send(owner, :shell_writer_drained) end,
                 failure_receipt: {owner, failure}
               )

      child = info.pid
      assert_receive {:DOWN, ^child_ref, :process, ^child, _}
      refute_received :shell_writer_drained
      assert_receive {:minga_drain_failed, ^failure, :writer_exit_unconfirmed}
      assert {:error, :writer_exit_unconfirmed} = SessionManager.drain()
      assert File.dir?(info.worktree_path)
    after
      signal_helper!("CONT", helper_pid)
    end

    HandledObserver.await(SessionManager, fn state ->
      if state.drain.pending == MapSet.new([other_id]), do: :old_group_settled
    end)

    refute_received :shell_writer_drained
    assert {:ok, %{draining?: true, mode: :now}} = SessionManager.drain(now?: true)
    assert {:messages, messages} = Process.info(other, :messages)
    assert {:session_drain, :now, manager} in messages
    :ok = :sys.resume(other)
    assert_receive :shell_writer_drained
    assert File.dir?(info.worktree_path)
  end

  test "retiring a launch before the shell bootstrap release never runs the payload", %{
    tmp_dir: dir
  } do
    owner = self()
    repo = init_repo(dir)
    {receipt, info} = prepare_real_child(repo, dir)
    {handle, tag, authority} = ready(receipt, info, "shell bootstrap")
    :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, :ok}
    :ok = SessionManager.acknowledge_runner_child(receipt, authority, tag)
    register = shell_writer(info.pid)

    writer =
      Task.async(fn ->
        Operation.open(["printf started > marker"], info.worktree_path, [], [],
          deadline: System.monotonic_time(:millisecond) + wait_timeout(),
          register_group: fn port, pgid, transport, deadline ->
            send(owner, {:writer_held, self()})
            receive do: (:release -> register.(port, pgid, transport, deadline))
          end
        )
      end)

    worker = writer.pid
    assert_receive {:writer_held, ^worker}
    child = info.pid
    child_ref = Process.monitor(child)
    assert :ok = SessionManager.retire_runner_child(receipt, authority)
    assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}
    send(worker, :release)
    assert {:error, "retired_child"} = Task.await(writer)
    refute File.exists?(Path.join(info.worktree_path, "marker"))
  end

  test "a bootstrap receipt that reaches custody after its deadline cannot release a writer", %{
    tmp_dir: dir
  } do
    {_receipt, info} = published_real_child(init_repo(dir), dir)
    register = shell_writer(info.pid)
    deadline = System.monotonic_time(:millisecond) + wait_timeout()

    assert {:error, "timeout"} =
             Operation.open(["printf started > expired_marker"], info.worktree_path, [], [],
               deadline: deadline,
               register_group: fn port, pgid, transport, _deadline ->
                 register.(port, pgid, transport, System.monotonic_time(:millisecond) - 1)
               end
             )

    refute File.exists?(Path.join(info.worktree_path, "expired_marker"))
  end

  @tag :sandbox_os
  @tag skip: if(:os.type() == {:unix, :linux}, do: false, else: "Bubblewrap is Linux only")
  test "a vanished launcher group cannot discharge a Bubblewrap namespace writer", %{tmp_dir: dir} do
    Minga.Test.SandboxEnabled.use!()
    owner = self()
    {receipt, info} = published_real_child(init_repo(dir), dir)
    child = info.pid
    child_ref = Process.monitor(child)
    key = {receipt.manager, receipt.ref}
    register = shell_writer(child)

    task =
      Task.Supervisor.async_nolink(Minga.Eval.TaskSupervisor, fn ->
        bubblewrap_shell(
          info.worktree_path,
          ~s(IFS= read -r input; printf 'got:%s\\n' "$input"; IFS= read -r hold),
          register,
          input?: true,
          on_input_ready: fn writer ->
            send(owner, {:sandbox_input, writer})
            :ok
          end,
          on_data: fn bytes ->
            send(owner, {:sandbox_output, bytes})
            :ok
          end
        )
      end)

    assert_receive {:sandbox_input, input}
    assert :ok = input.("original input\n", false)
    assert_receive {:sandbox_output, "got:original input\n"}
    %{os_writers: writers} = :sys.get_state(LaunchCustody).launches[key]
    [{writer_ref, %{namespace: %{observer: observer}}}] = Map.to_list(writers)

    # Hold only the namespace's independent observation, not the launcher group
    # observer or the broker. The real sandbox and its launcher both get cancelled.
    assert :erlang.suspend_process(observer)

    try do
      Process.exit(task.pid, :kill)
      assert {:exit, :killed} = Task.yield(task, wait_timeout())

      assert {:ok, %{draining?: true}} =
               SessionManager.drain(stop_fun: fn -> send(owner, :sandbox_writer_drained) end)

      assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}

      assert :launcher_gone =
               HandledObserver.await(LaunchCustody, fn state ->
                 case get_in(state.launches, [key, :os_writers, writer_ref]) do
                   %{group: %{status: :gone}} -> :launcher_gone
                   nil -> :wrongly_reclaimed
                   _still_running -> nil
                 end
               end)

      refute_received :sandbox_writer_drained
      assert File.dir?(info.worktree_path)
    after
      :erlang.resume_process(observer)
    end

    assert_receive :sandbox_writer_drained
    assert File.dir?(info.worktree_path)
  end

  @tag :sandbox_os
  @tag skip: if(:os.type() == {:unix, :linux}, do: false, else: "Bubblewrap is Linux only")
  test "a Bubblewrap command cannot run if its launch retires before namespace admission", %{
    tmp_dir: dir
  } do
    Minga.Test.SandboxEnabled.use!()
    owner = self()
    {_receipt, info} = published_real_child(init_repo(dir), dir)
    child = info.pid
    child_ref = Process.monitor(child)
    register = shell_writer(child)
    marker = Path.join(info.worktree_path, "ran")
    Minga.Test.RealGit.use!()
    File.write!(Path.join(info.worktree_path, "stage_me"), "staged under Bubblewrap")

    assert {:ok, "Staged 1 file(s): stage_me"} =
             GitTools.stage(info.worktree_path, ["stage_me"],
               sandbox_backend: Bubblewrap,
               register_group: register
             )

    assert git!(info.worktree_path, ["diff", "--cached", "--name-only"]) == "stage_me\n"

    assert {:ok, "stdin-eof"} =
             bubblewrap_shell(
               info.worktree_path,
               "IFS= read -r input || printf stdin-eof",
               register
             )

    task =
      Task.async(fn ->
        bubblewrap_shell(info.worktree_path, "printf executed > ran", fn port,
                                                                         pgid,
                                                                         :bubblewrap,
                                                                         outer_deadline ->
          with {:ok, grant} <- register.(port, pgid, :bubblewrap, outer_deadline) do
            {:ok,
             fn pid, deadline ->
               send(owner, {:sandbox_before_grant, pid})
               receive do: (:try_grant -> grant.(pid, deadline))
             end}
          end
        end)
      end)

    assert_receive {:sandbox_before_grant, sandbox_pid}
    assert is_integer(sandbox_pid) and sandbox_pid > 1
    refute File.exists?(marker)

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(stop_fun: fn -> send(owner, :unreleased_sandbox_drained) end)

    assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}
    send(task.pid, :try_grant)
    assert {:error, :retired_child} = Task.await(task, wait_timeout())
    assert_receive :unreleased_sandbox_drained
    refute File.exists?(marker)
  end

  test "a replacement broker waits for an old published writer and retains the checkout", %{
    tmp_dir: dir
  } do
    repo = init_repo(dir)
    owner = self()
    broker = Process.whereis(SessionManager)
    {_receipt, info} = published_real_child(repo, dir)
    child = info.pid
    child_ref = Process.monitor(child)
    provider = ProviderLifecycle.pid(:sys.get_state(child).provider)

    writer =
      spawn_link(fn ->
        receive do
          :finish_old_write ->
            File.write!(Path.join(info.worktree_path, "last-edit"), "old writer completed")
        end
      end)

    assert {:error, :provider_mismatch} =
             SessionManager.register_effect_workers(broker, child, provider, [writer])

    assert {:error, :invalid_effect_workers} = register_provider_writers(child, [make_ref()])
    assert :ok = register_provider_writers(child, [writer])
    replacement = restart_broker(broker)
    assert_receive {:DOWN, ^child_ref, :process, ^child, _reason}
    assert {:error, :not_found} = SessionManager.get_session(replacement, info.session_id)

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(replacement,
               stop_fun: fn -> send(owner, :old_writer_drained) end
             )

    refute_received :old_writer_drained
    send(writer, :finish_old_write)
    assert_receive :old_writer_drained
    assert File.read!(Path.join(info.worktree_path, "last-edit")) == "old writer completed"
  end

  for terminal <- [:settles, :dies] do
    @tag terminal: terminal
    test "drain waits for a held writer when an already published child #{terminal}", %{
      tmp_dir: dir,
      terminal: terminal
    } do
      owner = self()
      repo = init_repo(dir)
      {_receipt, info} = published_real_child(repo, dir)
      child = info.pid
      monitor = Process.monitor(child)
      writer = spawn_link(fn -> receive do: (:finish -> :ok) end)
      assert :ok = register_provider_writers(child, [writer])

      :ok = :sys.suspend(child)

      try do
        assert {:ok, %{draining?: true}} =
                 SessionManager.drain(stop_fun: fn -> send(owner, :published_child_drained) end)

        assert {:ok, ^child} = SessionManager.get_session(info.session_id)
        refute_received {:DOWN, ^monitor, :process, ^child, _reason}
      after
        case terminal do
          :settles -> :sys.resume(child)
          :dies -> Process.exit(child, :kill)
        end
      end

      assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
      refute_received :published_child_drained
      send(writer, :finish)
      assert_receive :published_child_drained
      assert File.dir?(info.worktree_path)
    end
  end

  test "an old cleanup cannot discharge a replacement's reused launch ref", %{tmp_dir: dir} do
    owner = self()
    broker = Process.whereis(SessionManager)
    launch = Launch.new(owner, "agent-1", 1)
    {old_opts, allocate_old} = gated_checkout(Path.join(dir, "old"))

    old_prepare =
      Task.async(fn ->
        prepare_from_broker(launch, Keyword.put(old_opts, :session_manager, broker))
      end)

    assert_receive {^allocate_old, old_worker, old_path, old_branch}
    replacement = restart_broker(broker)
    assert {:error, :broker_exited} = Task.await(old_prepare, wait_timeout())

    {new_opts, allocate_new} = gated_checkout(Path.join(dir, "new"))

    new_prepare =
      Task.async(fn ->
        prepare_from_broker(launch, Keyword.put(new_opts, :session_manager, replacement))
      end)

    assert_receive {^allocate_new, new_worker, new_path, new_branch}

    assert {:ok, %{draining?: true}} =
             SessionManager.drain(replacement,
               stop_fun: fn -> send(owner, :both_generations_drained) end
             )

    assert {:error, :retired_child} = Task.await(new_prepare, wait_timeout())
    send(old_worker, allocate_old)
    assert_receive {:discarded_checkout, ^old_path, ^old_branch}

    assert HandledObserver.await(replacement, fn state ->
             not MapSet.member?(state.drain.pending, {broker, launch.ref}) and
               MapSet.member?(state.drain.pending, {replacement, launch.ref}) and
               Map.has_key?(state.runner_launches, launch.ref)
           end)

    refute_received :both_generations_drained
    send(new_worker, allocate_new)
    assert_receive {:discarded_checkout, ^new_path, ^new_branch}
    assert_receive :both_generations_drained
  end

  test "custody checks its own absolute deadline before granting publication", %{tmp_dir: dir} do
    repo = init_repo(dir)
    {receipt, info} = prepare_real_child(repo, dir)
    {handle, tag, authority} = ready(receipt, info, "fell out of time")
    child = info.pid
    monitor = Process.monitor(child)
    key = {receipt.manager, receipt.ref}

    :sys.replace_state(LaunchCustody, fn state ->
      put_in(state.launches[key].publication_deadline, System.monotonic_time(:millisecond))
    end)

    assert :ok = SessionManager.finalize_runner_child(receipt, handle, authority, tag)
    assert_receive {:runner_child_finalized, ^receipt, ^authority, ^tag, {:error, :retired_child}}
    assert_receive {:DOWN, ^monitor, :process, ^child, _reason}
    assert {:error, :not_found} = SessionManager.get_session(info.session_id)

    assert HandledObserver.await(
             receipt.manager,
             &(not Map.has_key?(&1.runner_launches, receipt.ref))
           )

    refute File.exists?(info.worktree_path)
  end

  test "custody binding is one-shot for the live owner" do
    assert {:ok, _table, _token} = LaunchCustody.bind(:binding_test_group, :binding_test_hosted)

    assert {:error, :already_bound} =
             LaunchCustody.bind(:binding_test_group, :binding_test_hosted)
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

  defp published_real_child(repo, dir) do
    {receipt, info} = prepare_real_child(repo, dir)
    activate(receipt, info, "published child")
    {receipt, info}
  end

  defp bubblewrap_shell(cwd, command, register, opts \\ []) do
    {:ok, policy} = SandboxPolicy.for_workspace(cwd)

    Shell.execute(
      command,
      cwd,
      30,
      [sandbox: policy, sandbox_backend: Bubblewrap, register_group: register] ++ opts
    )
  end

  defp shell_writer(child) do
    state = :sys.get_state(child)
    LaunchCustody.shell_writer(state.runner_child_admission, state.runner_custody_writer)
  end

  defp signal_helper!(signal, helper_pid) do
    assert {"", 0} = System.cmd("/bin/kill", ["-#{signal}", Integer.to_string(helper_pid)])
  end

  defp prepare_from_broker(launch, opts) do
    RemoteAPI.prepare_remote_subagent(launch, opts)
  catch
    :exit, _reason -> {:error, :broker_exited}
  end

  defp register_provider_writers(child, workers) do
    state = :sys.get_state(child)
    provider = ProviderLifecycle.pid(state.provider)
    owner = self()
    ref = make_ref()

    :sys.replace_state(provider, fn provider_state ->
      result =
        LaunchCustody.register_effect_workers(
          state.runner_child_admission,
          state.runner_provider_effect_key,
          workers
        )

      send(owner, {ref, result})
      provider_state
    end)

    assert_receive {^ref, result}
    result
  end

  defp restart_broker(broker) do
    ref = Process.monitor(broker)
    Process.exit(broker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^broker, :killed}
    await_replacement_broker(broker)
  end

  defp await_replacement_broker(broker) do
    HandledObserver.await(Minga.Services.Supervisor, fn _state ->
      case Process.whereis(SessionManager) do
        pid when is_pid(pid) and pid != broker -> pid
        _restarting -> nil
      end
    end)
  end

  defp hold_session_start(supervisor, owner) do
    receive do
      {:"$gen_call", from, {:start_child, _} = request} ->
        {:ok, child} = GenServer.call(supervisor, request)
        send(owner, {:custody_child_created, child})

        receive do
          :return_child -> GenServer.reply(from, {:ok, child})
        after
          wait_timeout() -> raise "custody child start not released"
        end

        hold_session_start(supervisor, owner)

      {:"$gen_call", from, request} ->
        GenServer.reply(from, GenServer.call(supervisor, request))
        hold_session_start(supervisor, owner)
    end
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
