defmodule MingaAgent.RemoteSubagentWorktreeTest do
  use ExUnit.Case, async: false

  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager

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

  test "start_remote_subagent creates an isolated git worktree, authorizes transcript/messages, and cleans up",
       %{
         tmp_dir: dir
       } do
    repo = Path.join(dir, "repo")
    worktree_base = Path.join(dir, "worktrees")
    File.mkdir_p!(repo)

    git!(repo, ["init", "-q"])
    git!(repo, ["config", "user.email", "test@minga.dev"])
    git!(repo, ["config", "user.name", "Minga Test"])
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "README.md"])
    git!(repo, ["commit", "-q", "-m", "init"])
    git!(repo, ["remote", "add", "origin", "git@github.com:jsmestad/minga-test.git"])

    caps = RemoteAPI.worker_capabilities(repo_roots: [repo])
    assert caps.draining? == false
    assert caps.schedulers_online >= 1
    assert :git in caps.toolchains
    assert [%{path: ^repo, remote_url: "github.com/jsmestad/minga-test"}] = caps.repos

    assert {:ok, info} =
             RemoteAPI.start_remote_subagent(
               repo_root: repo,
               worktree_base_dir: worktree_base,
               child_id: "agent-1",
               task: "Inspect repo in worktree",
               worktree_fun: &Minga.Git.System.add_worktree/3,
               remove_worktree_fun: fn root, wt ->
                 Minga.Git.System.remove_worktree(root, wt, force: true)
               end,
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

    assert File.dir?(info.worktree_path)
    assert String.starts_with?(info.branch, "minga/subagent/agent-1-")
    assert String.starts_with?(info.worktree_path, worktree_base)
    assert File.regular?(Path.join(info.worktree_path, "README.md"))

    assert {:ok, {_live_from, {:replace, :changed, _snapshot, _counts}}} =
             RemoteAPI.editor_transcript(info.session_id, info.token, info.pid, :snapshot)

    assert {:error, :unauthorized} =
             RemoteAPI.editor_transcript(info.session_id, "wrong-token", info.pid, :snapshot)

    assert {:ok, messages} = RemoteAPI.session_messages(info.session_id, info.token, info.pid)
    assert is_list(messages)

    assert :ok = Session.abort(info.pid)
    assert :ok = RemoteAPI.stop_session(info.session_id, info.token)
    assert :ok = Minga.Git.System.remove_worktree(repo, info.worktree_path, force: true)
    refute File.exists?(info.worktree_path)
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

  test "start_remote_subagent preserves explicit scratch and unavailable working folders", %{
    tmp_dir: dir
  } do
    scratch_dir = Path.join(dir, "remote-scratch")
    File.mkdir_p!(scratch_dir)

    stub_context =
      MingaAgent.SubagentContext.new(
        provider_module: Minga.Test.StubProvider,
        provider_name: "stub",
        provider_id: "stub",
        provider_source: {:test, :stub}
      )

    assert {:ok, scratch_info} =
             RemoteAPI.start_remote_subagent(
               repo_root: scratch_dir,
               worktree?: false,
               child_id: "agent-scratch",
               task: "Run in remote scratch",
               parent_context: stub_context,
               provider_opts: [working_folder: {:scratch, scratch_dir}]
             )

    on_exit(fn -> _ = RemoteAPI.stop_session(scratch_info.session_id, scratch_info.token) end)

    assert Session.working_folder(scratch_info.pid) == {:scratch, scratch_dir}
    assert :ok = RemoteAPI.stop_session(scratch_info.session_id, scratch_info.token)

    assert {:ok, unavailable_info} =
             RemoteAPI.start_remote_subagent(
               repo_root: scratch_dir,
               worktree?: false,
               child_id: "agent-unavailable",
               task: "Run with unavailable folder",
               parent_context: stub_context,
               provider_opts: [working_folder: {:unavailable, :none}]
             )

    on_exit(fn ->
      _ = RemoteAPI.stop_session(unavailable_info.session_id, unavailable_info.token)
    end)

    assert Session.working_folder(unavailable_info.pid) == {:unavailable, :none}
    assert :ok = RemoteAPI.stop_session(unavailable_info.session_id, unavailable_info.token)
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
