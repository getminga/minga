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

    assert {:ok, {:replace, :changed, _snapshot, _counts}} =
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

  defp git!(cwd, args) do
    env = [
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_SYSTEM", "/dev/null"}
    ]

    {out, 0} = System.cmd("git", args, cd: cwd, env: env, stderr_to_stdout: true)
    out
  end
end
