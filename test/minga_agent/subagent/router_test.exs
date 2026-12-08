defmodule MingaAgent.Subagent.RouterTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.Router

  @local_repo %{
    path: "/Users/justin/code/self/minga",
    basename: "minga",
    remote_url: "github.com/jsmestad/minga"
  }

  @linux_worker %{
    server_name: "basement",
    node: :minga@basement,
    capabilities: %{
      node: :minga@basement,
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
    },
    matched_repo_path: "/home/justin/code/minga"
  }

  describe "resolve/1 under :auto" do
    test "routes clean worktree task to online Linux worker with matching repository" do
      assert {:ok,
              {:remote,
               %{
                 server_name: "basement",
                 matched_repo_path: "/home/justin/code/minga",
                 worktree?: true
               }}} =
               Router.resolve(
                 host: :auto,
                 platform: :any,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> [] end,
                 workers_fun: fn opts ->
                   assert opts[:platform] == :linux
                   [@linux_worker]
                 end
               )
    end

    test "keeps :macos tasks local even when a Linux worker is connected" do
      assert {:ok, :local} =
               Router.resolve(
                 host: :auto,
                 platform: :macos,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> [] end,
                 workers_fun: fn _ -> [@linux_worker] end
               )
    end

    test "keeps worktree: false and uncommitted local editor buffer edits local under worktree: nil" do
      assert {:ok, :local} =
               Router.resolve(
                 host: :auto,
                 worktree: false,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> [] end,
                 workers_fun: fn _ -> [@linux_worker] end
               )

      assert {:ok, :local} =
               Router.resolve(
                 host: :auto,
                 worktree: nil,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> ["/Users/justin/code/self/minga/lib/foo.ex"] end,
                 workers_fun: fn _ -> [@linux_worker] end
               )

      # Explicit worktree: true still offloads to Linux even when local buffers are dirty.
      assert {:ok, {:remote, %{server_name: "basement"}}} =
               Router.resolve(
                 host: :auto,
                 worktree: true,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> ["/Users/justin/code/self/minga/lib/foo.ex"] end,
                 workers_fun: fn _ -> [@linux_worker] end
               )
    end

    test "falls back to :local when no matching worker is reachable or project is not a git repo" do
      assert {:ok, :local} =
               Router.resolve(
                 host: :auto,
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 dirty_files_fun: fn _ -> [] end,
                 workers_fun: fn _ -> [] end
               )

      assert {:ok, :local} =
               Router.resolve(
                 host: :auto,
                 project_root: "/tmp/scratch",
                 repo_info_fun: fn _ -> nil end,
                 dirty_files_fun: fn _ -> [] end,
                 workers_fun: fn _ -> [@linux_worker] end
               )
    end
  end

  describe "named remote and local targeting" do
    test "targets a named worker or returns an explicit rejection reason" do
      assert {:ok, {:remote, %{server_name: "basement"}}} =
               Router.resolve(
                 host: {:remote, "basement"},
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 workers_fun: fn opts ->
                   assert opts[:server_name] == "basement"
                   [@linux_worker]
                 end
               )

      assert {:error, msg} =
               Router.resolve(
                 host: {:remote, "basement"},
                 project_root: "/Users/justin/code/self/minga",
                 repo_info_fun: fn _ -> @local_repo end,
                 workers_fun: fn _ -> [] end,
                 all_workers_fun: fn ->
                   [
                     %{
                       server_name: "basement",
                       node: :minga@basement,
                       status: :connected,
                       capabilities: %{@linux_worker.capabilities | draining?: true}
                     }
                   ]
                 end
               )

      assert msg =~ "draining"
    end

    test "rejects :local when required platform does not match local OS" do
      assert {:error, msg} =
               Router.resolve(
                 host: :local,
                 platform: :linux,
                 current_os: :macos
               )

      assert msg =~ "does not match platform linux"
    end
  end

  test "environment_lines summarizes connected workers and returns empty when none are connected" do
    assert [] = Router.environment_lines(fn -> [] end)

    assert [line] =
             Router.environment_lines(fn ->
               [
                 %{
                   server_name: "basement",
                   node: :minga@basement,
                   status: :connected,
                   capabilities: @linux_worker.capabilities
                 }
               ]
             end)

    assert line =~ "basement (linux, x86_64, 16 CPUs)"
  end
end
