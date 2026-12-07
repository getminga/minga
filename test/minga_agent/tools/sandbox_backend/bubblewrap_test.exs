defmodule MingaAgent.Tools.SandboxBackend.BubblewrapTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxPolicy

  # The argument list is the public contract of the backend: each element reaches
  # `bwrap` as its own argv entry, so these tests read the list, not a string.
  defp args(policy), do: Bubblewrap.build_args(policy)

  defp index_of(args, flag, value) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_index(&(&1 == [flag, value]))
  end

  describe "build_args/1" do
    test "mounts the workspace read-write and the toolchain read-only" do
      policy = %SandboxPolicy{workspace: "/work/project", toolchain_paths: ["/opt/toolchain"]}
      args = args(policy)

      assert "--bind" in args

      assert Enum.chunk_every(args, 3, 1, :discard)
             |> Enum.member?(["--bind", "/work/project", "/work/project"])
    end

    test "mounts a read-only workspace without a writable bind" do
      policy = %SandboxPolicy{workspace: "/work/project", workspace_access: :read_only}

      assert Enum.chunk_every(args(policy), 3, 1, :discard)
             |> Enum.member?(["--ro-bind", "/work/project", "/work/project"])

      refute "--bind" in args(policy)
    end

    test "creates temporary directories before binds so a workspace under /tmp or home stays visible" do
      policy = %SandboxPolicy{workspace: "/tmp/project", home: "/tmp"}
      args = args(policy)

      tmpfs = index_of(args, "--tmpfs", "/tmp")
      workspace = Enum.find_index(args, &(&1 == "--bind"))

      assert tmpfs < workspace
    end

    test "recreates a symlinked system directory instead of binding its target" do
      root = Minga.Test.TempDir.create!()
      File.mkdir_p!(Path.join(root, "real"))
      File.ln_s!("real", Path.join(root, "link"))

      policy = %SandboxPolicy{
        workspace: "/work/project",
        toolchain_paths: [Path.join(root, "link")]
      }

      assert Enum.chunk_every(args(policy), 3, 1, :discard)
             |> Enum.member?(["--symlink", "real", Path.join(root, "link")])
    end

    test "denies network by default and shares it only when the policy allows" do
      assert "--unshare-net" in args(%SandboxPolicy{workspace: "/work/project"})

      refute "--unshare-net" in args(%SandboxPolicy{
               workspace: "/work/project",
               allow_network: true
             })
    end

    test "isolates PID and IPC namespaces, starts a new session and dies with its parent" do
      args = args(%SandboxPolicy{workspace: "/work/project"})

      for flag <- ~w(--unshare-pid --unshare-ipc --new-session --die-with-parent) do
        assert flag in args
      end
    end

    test "clears the environment, then sets only allowlisted and explicit variables" do
      System.put_env("MINGA_BWRAP_TEST_ALLOWED", "yes")
      on_exit(fn -> System.delete_env("MINGA_BWRAP_TEST_ALLOWED") end)

      policy = %SandboxPolicy{
        workspace: "/work/project",
        env_allowlist: ["MINGA_BWRAP_TEST_ALLOWED", "MINGA_BWRAP_TEST_UNSET"],
        env: [{"EXPLICIT", "1"}]
      }

      args = args(policy)

      assert "--clearenv" in args
      assert index_of(args, "--setenv", "MINGA_BWRAP_TEST_ALLOWED") != nil
      assert index_of(args, "--setenv", "EXPLICIT") != nil
      refute "MINGA_BWRAP_TEST_UNSET" in args
    end

    test "keeps protected paths read-only over a writable bind, and tolerates a missing one" do
      policy = %SandboxPolicy{
        workspace: "/work/project",
        protected_paths: ["/work/project/.git/hooks"]
      }

      args = args(policy)

      assert Enum.chunk_every(args, 3, 1, :discard)
             |> Enum.member?([
               "--ro-bind-try",
               "/work/project/.git/hooks",
               "/work/project/.git/hooks"
             ])

      assert Enum.find_index(args, &(&1 == "--bind")) <
               Enum.find_index(args, &(&1 == "--ro-bind-try"))
    end

    test "includes extra read-only and read-write binds" do
      policy = %SandboxPolicy{
        workspace: "/work/project",
        extra_ro_binds: [{"/opt/go", "/opt/go"}],
        extra_rw_binds: [{"/opt/cache", "/opt/cache"}]
      }

      chunks = Enum.chunk_every(args(policy), 3, 1, :discard)

      assert ["--ro-bind", "/opt/go", "/opt/go"] in chunks
      assert ["--bind", "/opt/cache", "/opt/cache"] in chunks
    end
  end

  describe "wrap_argv/2" do
    test "keeps every argument as its own element, so quoting cannot change the command" do
      if Bubblewrap.available?() do
        workspace = "/work/it's a \"project\"; rm -rf"
        policy = %SandboxPolicy{workspace: workspace}

        assert {:ok, argv} = Bubblewrap.wrap_argv(policy, ["/bin/sh", "-c", "echo 'hi'; exit 3"])

        assert workspace in argv
        assert Enum.take(argv, -4) == ["--", "/bin/sh", "-c", "echo 'hi'; exit 3"]
      end
    end

    test "reports the backend as unavailable when bwrap is not installed" do
      if not Bubblewrap.available?() do
        assert {:error, :backend_unavailable} =
                 Bubblewrap.wrap_argv(%SandboxPolicy{workspace: "/work"}, ["/bin/true"])
      end
    end
  end

  describe "wrap_command/2" do
    test "shell-escapes every argument, including paths with quotes and the command itself" do
      if Bubblewrap.available?() do
        policy = %SandboxPolicy{workspace: "/work/it's here"}

        assert {:ok, wrapped} = Bubblewrap.wrap_command(policy, "echo 'hello world'")

        assert wrapped =~ "'/work/it'\\''s here'"
        assert wrapped =~ "'/bin/sh' '-c' 'echo '\\''hello world'\\'''"
      end
    end
  end
end
