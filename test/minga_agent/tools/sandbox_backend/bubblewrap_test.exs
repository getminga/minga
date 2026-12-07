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

  defp chunks(policy), do: Enum.chunk_every(args(policy), 3, 1, :discard)

  # The backend binds the canonical source, so a policy built by hand needs canonical paths
  # where the temporary directory sits behind a symlink, as macOS's does under /private/var.
  defp canonical_tmp!, do: SandboxPolicy.canonical_path(Minga.Test.TempDir.create!())

  describe "build_args/1" do
    test "starts from the whole machine read-only, then mounts the workspace read-write" do
      policy = %SandboxPolicy{workspace: "/work/project"}
      args = args(policy)

      assert Enum.take(args, 3) == ["--ro-bind", "/", "/"]
      assert ["--proc", "/proc"] in Enum.chunk_every(args, 2, 1, :discard)
    end

    test "mounts a read-only workspace without a writable bind" do
      policy = %SandboxPolicy{workspace: "/work/project", workspace_access: :read_only}

      refute Enum.any?(chunks(policy), &match?(["--bind", _, "/work/project"], &1))
    end

    test "binds only the policy's writable directories, and only when they exist" do
      dir = canonical_tmp!()
      missing = Path.join(dir, "missing")

      policy = %SandboxPolicy{
        workspace: dir,
        allow_write: [missing],
        extra_rw_binds: [{dir, dir}],
        scratch_paths: [dir]
      }

      binds = for ["--bind", source, destination] <- chunks(policy), do: {source, destination}

      assert {dir, dir} in binds
      refute Enum.any?(binds, fn {_source, destination} -> destination == missing end)
    end

    test "hides a denied directory and a denied file, then re-allows a path inside the region" do
      dir = Minga.Test.TempDir.create!()
      denied = Path.join(dir, "secrets")
      file = Path.join(dir, "token")
      File.mkdir_p!(Path.join(denied, "public"))
      File.write!(file, "x")
      File.write!(Path.join(denied, "public/ok.txt"), "ok")

      policy = %SandboxPolicy{
        workspace: "/work/project",
        deny_read: [denied, file, Path.join(dir, "absent")],
        allow_read: [Path.join(denied, "public")]
      }

      args = args(policy)

      assert index_of(args, "--tmpfs", denied)
      assert ["--ro-bind", "/dev/null", file] in chunks(policy)
      refute Enum.member?(args, Path.join(dir, "absent"))

      reallow =
        Enum.find_index(
          chunks(policy),
          &(&1 == ["--ro-bind", Path.join(denied, "public"), Path.join(denied, "public")])
        )

      assert index_of(args, "--tmpfs", denied) < reallow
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

    test "clears the environment, then sets the policy environment minus excluded names" do
      System.put_env("MINGA_BWRAP_TEST_API_KEY", "hunter2")
      on_exit(fn -> System.delete_env("MINGA_BWRAP_TEST_API_KEY") end)

      policy = %SandboxPolicy{
        workspace: "/work/project",
        scratch_paths: ["/tmp/minga-agent-1"],
        env: [{"EXPLICIT", "1"}]
      }

      args = args(policy)

      assert "--clearenv" in args
      assert index_of(args, "--setenv", "PATH") != nil
      assert index_of(args, "--setenv", "EXPLICIT") != nil

      assert ["--setenv", "TMPDIR", "/tmp/minga-agent-1"] in Enum.chunk_every(
               args,
               3,
               1,
               :discard
             )

      refute index_of(args, "--setenv", "MINGA_BWRAP_TEST_API_KEY")
    end

    test "keeps protected and deny_write paths read-only over a writable bind, and tolerates a missing one" do
      dir = canonical_tmp!()

      policy = %SandboxPolicy{
        workspace: dir,
        protected_paths: [Path.join(dir, ".git/hooks")],
        deny_write: [Path.join(dir, "vendor")]
      }

      chunks = chunks(policy)
      hooks = Path.join(dir, ".git/hooks")

      assert ["--ro-bind-try", hooks, hooks] in chunks
      assert ["--ro-bind-try", Path.join(dir, "vendor"), Path.join(dir, "vendor")] in chunks

      assert Enum.find_index(chunks, &match?(["--bind", ^dir, ^dir], &1)) <
               Enum.find_index(chunks, &match?(["--ro-bind-try", _, _], &1))
    end

    test "ignores allow_mach_lookup, which is a macOS setting" do
      with_lookup =
        args(%SandboxPolicy{workspace: "/work", allow_mach_lookup: ["com.example.svc"]})

      assert with_lookup == args(%SandboxPolicy{workspace: "/work"})
    end
  end

  describe "wrap_argv/2" do
    test "keeps every argument as its own element, so quoting cannot change the command" do
      if Bubblewrap.available?() do
        workspace = Path.join(Minga.Test.TempDir.create!(), "it's a \"project\"; rm -rf")
        File.mkdir_p!(workspace)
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
        workspace = Path.join(Minga.Test.TempDir.create!(), "it's here")
        File.mkdir_p!(workspace)
        policy = %SandboxPolicy{workspace: workspace}

        assert {:ok, wrapped} = Bubblewrap.wrap_command(policy, "echo 'hello world'")

        assert wrapped =~ "/it'\\''s here'"
        assert wrapped =~ "'/bin/sh' '-c' 'echo '\\''hello world'\\'''"
      end
    end
  end
end
