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
      policy = %SandboxPolicy{
        workspace: "/work/project",
        scratch_paths: ["/tmp/minga-agent-1"],
        host_env: %{"PATH" => "/usr/bin", "MINGA_BWRAP_TEST_API_KEY" => "hunter2"},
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

    test "binds an existing protected or deny_write path read-only over a writable bind" do
      dir = canonical_tmp!()
      File.mkdir_p!(Path.join(dir, ".git/hooks"))
      File.mkdir_p!(Path.join(dir, "vendor"))
      hooks = Path.join(dir, ".git/hooks")
      vendor = Path.join(dir, "vendor")

      policy = %SandboxPolicy{workspace: dir, protected_paths: [hooks], deny_write: [vendor]}
      chunks = chunks(policy)

      assert ["--ro-bind-try", hooks, hooks] in chunks
      assert ["--ro-bind-try", vendor, vendor] in chunks

      assert Enum.find_index(chunks, &match?(["--bind", ^dir, ^dir], &1)) <
               Enum.find_index(chunks, &match?(["--ro-bind-try", _, _], &1))
    end

    test "a protected path that does not exist gets a placeholder mounted read-only, so it cannot be created" do
      dir = canonical_tmp!()
      missing_file = Path.join(dir, ".minga.exs")
      missing_dir = Path.join(dir, ".minga")
      beyond = Path.join(dir, "no-such-dir/.bashrc")

      policy = %SandboxPolicy{
        workspace: dir,
        protected_paths: [missing_file, missing_dir, beyond]
      }

      chunks = chunks(policy)

      first_missing = Path.join(dir, "no-such-dir")

      for path <- [missing_file, missing_dir, first_missing] do
        assert ["--ro-bind", path, path] in chunks
        refute File.exists?(path), "build_args/1 creates nothing"
      end

      refute Enum.member?(args(policy), beyond)

      assert Bubblewrap.placeholders(policy) ==
               Enum.sort([missing_file, missing_dir, first_missing])
    end

    test "nothing is mounted for a missing protected path in a workspace the command cannot write" do
      dir = canonical_tmp!()

      policy = %SandboxPolicy{
        workspace: dir,
        workspace_access: :read_only,
        protected_paths: [Path.join(dir, ".minga.exs")]
      }

      assert Bubblewrap.placeholders(policy) == []
    end

    test "directories above a protected path are mount points beneath the writable binds" do
      dir = canonical_tmp!()
      vendor = Path.join(dir, "vendor")
      lib = Path.join(vendor, "lib")
      File.mkdir_p!(lib)

      chunks =
        chunks(%SandboxPolicy{workspace: dir, protected_paths: [Path.join(lib, ".bashrc")]})

      write = Enum.find_index(chunks, &(&1 == ["--bind", dir, dir]))

      for path <- [vendor, lib] do
        assert Enum.find_index(chunks, &(&1 == ["--ro-bind", path, path])) < write
      end

      refute ["--ro-bind", dir, dir] in chunks
    end

    test "a pinned directory is bound onto itself after the writable mounts, so it cannot be renamed" do
      dir = canonical_tmp!()
      File.mkdir_p!(Path.join(dir, ".git"))
      git = Path.join(dir, ".git")

      chunks = chunks(%SandboxPolicy{workspace: dir, pinned_paths: [git]})

      assert Enum.find_index(chunks, &(&1 == ["--bind", dir, dir])) <
               Enum.find_index(chunks, &(&1 == ["--bind", git, git]))
    end

    test "a writable directory inside a denied region is bound again after the read rules" do
      base = canonical_tmp!()
      workspace = Path.join(base, "project")
      extra = Path.join(base, "cache")
      File.mkdir_p!(workspace)
      File.mkdir_p!(extra)

      policy = %SandboxPolicy{
        workspace: workspace,
        deny_read: [base],
        allow_read: [workspace],
        allow_write: [extra]
      }

      chunks = chunks(policy)
      hide = Enum.find_index(chunks, &match?(["--tmpfs", ^base, _], &1))
      allow = Enum.find_index(chunks, &(&1 == ["--ro-bind", workspace, workspace]))

      binds =
        for {["--bind", ^workspace, ^workspace], index} <- Enum.with_index(chunks), do: index

      assert hide != nil
      assert allow > hide
      assert Enum.max(binds) > allow
      assert Enum.any?(chunks, &(&1 == ["--bind", extra, extra]))
    end

    test "loads the Unix socket filter unless the network or every Unix socket is allowed" do
      assert "--seccomp" in args(%SandboxPolicy{workspace: "/work/project"})
      refute "--seccomp" in args(%SandboxPolicy{workspace: "/work/project", allow_network: true})

      refute "--seccomp" in args(%SandboxPolicy{
               workspace: "/work/project",
               allow_all_unix_sockets: true
             })

      assert "--seccomp" in args(%SandboxPolicy{
               workspace: "/work/project",
               allow_unix_sockets: ["/var/run/docker.sock"]
             }),
             "a path list is macOS only"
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

        assert workspace in file_options(argv)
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

  # The NUL-separated options `bwrap` reads from the file named after the script.
  defp file_options(argv) do
    [_marker, file | _] = Enum.drop_while(argv, &(&1 != "minga-sandbox"))
    on_exit(fn -> File.rm(file) end)
    file |> File.read!() |> String.split(<<0>>)
  end

  describe "paths and commands with quotes" do
    test "stay single argv elements, so nothing needs shell escaping" do
      if Bubblewrap.available?() do
        workspace = Path.join(Minga.Test.TempDir.create!(), "it's here")
        File.mkdir_p!(workspace)
        policy = %SandboxPolicy{workspace: workspace}

        assert {:ok, argv} = Bubblewrap.wrap_argv(policy, ["/bin/sh", "-c", "echo 'hello world'"])

        assert workspace in file_options(argv)
        assert Enum.take(argv, -3) == ["/bin/sh", "-c", "echo 'hello world'"]
      end
    end
  end
end
