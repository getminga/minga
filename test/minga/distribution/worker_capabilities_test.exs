defmodule Minga.Distribution.WorkerCapabilitiesTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.WorkerCapabilities

  @moduletag :tmp_dir

  test "normalize_remote_url canonicalizes SSH, HTTPS, and SCP remotes identically" do
    assert WorkerCapabilities.normalize_remote_url("git@github.com:jsmestad/minga.git") ==
             "github.com/jsmestad/minga"

    assert WorkerCapabilities.normalize_remote_url("https://github.com/jsmestad/minga.git") ==
             "github.com/jsmestad/minga"

    assert WorkerCapabilities.normalize_remote_url("ssh://git@github.com/jsmestad/minga/") ==
             "github.com/jsmestad/minga"

    assert WorkerCapabilities.normalize_remote_url(nil) == nil
  end

  test "repo_info and discover_repos read git config and worktree pointers without shelling out",
       %{
         tmp_dir: dir
       } do
    workspace = Path.join(dir, "workspace")
    repo = Path.join(workspace, "minga")
    git_dir = Path.join(repo, ".git")
    File.mkdir_p!(git_dir)

    File.write!(
      Path.join(git_dir, "config"),
      """
      [core]
      \trepositoryformatversion = 0
      [remote "origin"]
      \turl = git@github.com:jsmestad/minga.git
      """
    )

    assert %{path: ^repo, basename: "minga", remote_url: "github.com/jsmestad/minga"} =
             WorkerCapabilities.repo_info(repo)

    assert [%{path: ^repo, basename: "minga", remote_url: "github.com/jsmestad/minga"}] =
             WorkerCapabilities.discover_repos([workspace])
  end

  test "match_requirements matches cross-OS mirrors by remote URL and rejects draining or conflicting repos" do
    linux_worker = %{
      node: :worker@basement,
      os: :linux,
      arch: "x86_64",
      schedulers_online: 16,
      toolchains: [:elixir, :go, :zig, :git],
      repo_roots: ["/home/justin/code"],
      repos: [
        %{
          path: "/home/justin/code/minga",
          basename: "minga",
          remote_url: "github.com/jsmestad/minga"
        }
      ],
      draining?: false
    }

    local_repo = %{
      path: "/Users/justin/code/self/minga",
      basename: "minga",
      remote_url: "github.com/jsmestad/minga"
    }

    assert {:ok, "/home/justin/code/minga"} =
             WorkerCapabilities.match_requirements(linux_worker, %{
               platform: :linux,
               toolchains: [:elixir, :zig],
               repo: local_repo
             })

    assert :mismatch =
             WorkerCapabilities.match_requirements(linux_worker, %{
               platform: :macos,
               repo: local_repo
             })

    assert :mismatch =
             WorkerCapabilities.match_requirements(%{linux_worker | draining?: true}, %{
               platform: :linux,
               repo: local_repo
             })

    assert :mismatch =
             WorkerCapabilities.match_requirements(linux_worker, %{
               platform: :linux,
               toolchains: [:rust],
               repo: local_repo
             })

    different_fork = %{
      path: "/Users/justin/code/other/minga",
      basename: "minga",
      remote_url: "github.com/other/minga"
    }

    assert :mismatch =
             WorkerCapabilities.match_requirements(linux_worker, %{
               platform: :linux,
               repo: different_fork
             })
  end
end
