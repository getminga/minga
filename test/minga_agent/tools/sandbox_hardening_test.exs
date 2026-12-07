defmodule MingaAgent.Tools.SandboxHardeningTest do
  # Unit tests for the pieces that harden the sandbox:
  # the seccomp program, the temporary directory check, the trusted Git layout,
  # the environment filter and the denial notice.
  # Nothing here starts a sandbox, so it runs on every host.
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.SandboxBackend.Availability
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxBackend.Seccomp
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxGit
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxTemp

  setup do
    %{dir: Minga.Test.TempDir.create!() |> SandboxPolicy.canonical_path()}
  end

  defp git!(dir, args) do
    {output, 0} =
      System.cmd(
        "git",
        ["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] ++
          args,
        cd: dir,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}],
        stderr_to_stdout: true
      )

    output
  end

  describe "Seccomp" do
    test "the filter is a whole number of BPF instructions that ends in the two return values" do
      assert {:ok, bytes} = Seccomp.unix_socket_filter()

      assert rem(byte_size(bytes), 8) == 0
      instructions = for <<code::little-16, _jt, _jf, k::little-32 <- bytes>>, do: {code, k}
      assert {0x06, 0x7FFF0000} in instructions
      assert {0x06, 0x00050001} in instructions
      assert {0x15, 1} in instructions, "compares the socket family with AF_UNIX"
      assert {0x15, 40} in instructions, "compares the socket family with AF_VSOCK"
      assert {0x15, 425} in instructions, "refuses io_uring"
    end

    test "printf_format writes every byte as an octal escape" do
      assert Seccomp.printf_format(<<0, 7, 37, 92, 255>>) == "\\000\\007\\045\\134\\377"
    end

    test "every jump lands inside the program" do
      {:ok, bytes} = Seccomp.unix_socket_filter()
      count = div(byte_size(bytes), 8)

      jumps =
        for {<<code::little-16, jt, jf, _k::little-32>>, index} <-
              bytes |> chunks_of_eight() |> Enum.with_index(),
            code in [0x15, 0x45],
            do: {index, jt, jf}

      assert jumps != []

      for {index, jt, jf} <- jumps do
        assert index + 1 + jt < count
        assert index + 1 + jf < count
      end
    end

    defp chunks_of_eight(bytes), do: for(<<chunk::binary-size(8) <- bytes>>, do: chunk)
  end

  describe "SandboxTemp" do
    test "creates a directory with mode 0700 and accepts it again", %{dir: dir} do
      path = Path.join(dir, "agent-tmp")

      assert :ok = SandboxTemp.ensure(path)
      assert :ok = SandboxTemp.ensure(path)
      assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
      assert Bitwise.band(mode, 0o777) == 0o700
    end

    test "refuses a directory that is not private", %{dir: dir} do
      path = Path.join(dir, "loose")
      File.mkdir_p!(path)
      File.chmod!(path, 0o755)

      assert {:error, :mode_is_not_0700} = SandboxTemp.ensure(path)
    end

    test "refuses a symlink and a plain file in its place", %{dir: dir} do
      target = Path.join(dir, "elsewhere")
      File.mkdir_p!(target)
      File.chmod!(target, 0o700)
      link = Path.join(dir, "link")
      File.ln_s!(target, link)
      file = Path.join(dir, "file")
      File.write!(file, "x")

      assert {:error, {:not_a_directory, :symlink}} = SandboxTemp.ensure(link)
      assert {:error, {:not_a_directory, :regular}} = SandboxTemp.ensure(file)
    end

    test "does not create missing parents", %{dir: dir} do
      assert {:error, :enoent} = SandboxTemp.ensure(Path.join(dir, "a/b"))
    end

    test "prefers XDG_RUNTIME_DIR when it is set", %{dir: dir} do
      assert SandboxTemp.path(nil, dir) == Path.join(dir, "minga-agent")
    end
  end

  describe "SandboxGit" do
    test "a repository's own layout pins .git and protects hooks and config", %{dir: dir} do
      git!(dir, ["init", "-q", "."])
      SandboxGit.forget(dir)

      layout = SandboxGit.layout(dir, nil, [])

      assert layout.pinned == [Path.join(dir, ".git")]
      assert Path.join(dir, ".git/hooks") in layout.protected
      assert Path.join(dir, ".git/config") in layout.protected
      assert layout.rw_binds == []
    end

    test "a .git file naming a directory that is not this worktree's is refused", %{dir: dir} do
      victim = Path.join(dir, "victim/.git")
      File.mkdir_p!(Path.join(victim, "worktrees/x"))
      git!(Path.dirname(victim), ["init", "-q", "."])
      work = Path.join(dir, "work")
      File.mkdir_p!(work)
      File.write!(Path.join(work, ".git"), "gitdir: #{victim}/worktrees/x\n")
      File.write!(Path.join(victim, "worktrees/x/commondir"), "../..\n")
      SandboxGit.forget(work)

      layout = SandboxGit.layout(work, nil, [])

      assert layout.rw_binds == []
      assert layout.protected == [Path.join(work, ".git")]
    end

    test "a .git that points at / or an ancestor grants nothing", %{dir: dir} do
      File.write!(Path.join(dir, ".git"), "gitdir: /\n")
      SandboxGit.forget(dir)

      assert %{rw_binds: [], protected: [protected]} = SandboxGit.layout(dir, nil, [])
      assert protected == Path.join(dir, ".git")
    end

    test "a linked worktree gets the shared Git directory, less hooks, config and redirects", %{
      dir: dir
    } do
      main = Path.join(dir, "main")
      File.mkdir_p!(main)
      git!(main, ["init", "-q", "."])
      git!(main, ["commit", "-q", "--allow-empty", "-m", "first"])
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      git!(main, ["worktree", "add", "-q", "../sibling", "-b", "sibling"])
      work = Path.join(dir, "feature")
      SandboxGit.forget(work)
      common = Path.join(main, ".git")

      layout = SandboxGit.layout(work, nil, [])

      assert layout.rw_binds == [{common, common}]

      for name <- ~w(hooks config commondir worktrees/sibling/commondir worktrees/sibling/gitdir) do
        assert Path.join(common, name) in layout.protected, name
      end

      {:ok, policy} = SandboxPolicy.for_workspace(work)
      scope = SandboxPolicy.scope(policy)
      assert common in scope.write_paths
      assert Path.join(common, "hooks") in scope.read_only_paths
    end

    test "nested repositories and protected names are found, and dependency directories are not searched",
         %{dir: dir} do
      nested = Path.join(dir, "vendor/lib")
      File.mkdir_p!(nested)
      git!(nested, ["init", "-q", "."])
      File.mkdir_p!(Path.join(dir, "node_modules/pkg/.git/hooks"))
      File.mkdir_p!(Path.join(dir, "sub"))
      File.write!(Path.join(dir, "sub/.gitmodules"), "")

      layout = SandboxGit.layout(dir, nil, ~w(.gitmodules))

      assert Path.join(nested, ".git") in layout.pinned
      assert Path.join(nested, ".git/hooks") in layout.protected
      assert Path.join(nested, ".git/config") in layout.protected
      assert Path.join(dir, "sub/.gitmodules") in layout.protected
      refute Enum.any?(layout.protected, &String.contains?(&1, "node_modules"))
    end
  end

  describe "SandboxGit redirect files" do
    test "commondir, gitdir and config.worktree are protected in every Git directory", %{dir: dir} do
      main = Path.join(dir, "main")
      nested = Path.join(main, "deps/lib")
      File.mkdir_p!(nested)
      git!(main, ["init", "-q", "."])
      git!(main, ["commit", "-q", "--allow-empty", "-m", "first"])
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      git!(nested, ["init", "-q", "."])
      submodule = Path.join(main, ".git/modules/sub")
      File.mkdir_p!(Path.join(submodule, "objects"))
      File.write!(Path.join(submodule, "HEAD"), "ref: refs/heads/main\n")

      own = SandboxGit.layout(main, nil, []).protected
      linked = SandboxGit.layout(Path.join(dir, "feature"), nil, []).protected

      git_dirs = [".git", ".git/worktrees/feature", ".git/modules/sub", "deps/lib/.git"]

      for git_dir <- git_dirs, name <- ~w(commondir gitdir config.worktree) do
        assert Path.join([main, git_dir, name]) in own, "#{git_dir}/#{name}"
      end

      for name <- ~w(commondir gitdir config.worktree) do
        assert Path.join([main, ".git/worktrees/feature", name]) in linked, name
      end
    end

    test "the layout is asked again when .git is replaced", %{dir: dir} do
      work = Path.join(dir, "work")
      File.mkdir_p!(work)
      git!(work, ["init", "-q", "."])
      assert SandboxGit.layout(work, nil, []).pinned == [Path.join(work, ".git")]

      main = Path.join(dir, "main")
      File.mkdir_p!(main)
      git!(main, ["init", "-q", "."])
      git!(main, ["commit", "-q", "--allow-empty", "-m", "first"])
      File.rm_rf!(work)
      git!(main, ["worktree", "add", "-q", "../work", "-b", "work"])

      common = Path.join(main, ".git")
      assert SandboxGit.layout(work, nil, []).rw_binds == [{common, common}]
    end

    test "running out of time to look for repositories is logged", %{dir: dir} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          SandboxGit.layout(dir, nil, [], scan_timeout_ms: 0)
        end)

      assert log =~ "stopped looking for repositories"
    end
  end

  describe "SandboxPolicy environment" do
    test "RELEASE_COOKIE is never passed on, and only Git's own GIT_CONFIG names are exempt" do
      host_env = %{
        "RELEASE_COOKIE" => "c",
        "GIT_CONFIG_COUNT" => "1",
        "GIT_CONFIG_KEY_0" => "a.b",
        "GIT_CONFIG_VALUE_0" => "v",
        "GIT_CONFIG_SECRET" => "s",
        "GIT_CONFIG_KEY_X" => "k"
      }

      names =
        %SandboxPolicy{workspace: "/work", host_env: host_env}
        |> SandboxPolicy.child_env()
        |> Enum.map(&elem(&1, 0))

      refute "RELEASE_COOKIE" in names
      refute "GIT_CONFIG_SECRET" in names
      refute "GIT_CONFIG_KEY_X" in names
      assert "GIT_CONFIG_COUNT" in names
      assert "GIT_CONFIG_KEY_0" in names
      assert "GIT_CONFIG_VALUE_0" in names
    end
  end

  describe "SandboxPolicy scope" do
    test "reports pinned paths and what Unix sockets a command can reach", %{dir: dir} do
      git!(dir, ["init", "-q", "."])
      SandboxGit.forget(dir)

      settings = %{
        deny_read: [],
        allow_read: [],
        allow_write: [],
        deny_write: [],
        allow_mach_lookup: [],
        excluded_commands: [],
        credential_env_vars: []
      }

      {:ok, none} =
        SandboxPolicy.for_workspace(dir, settings: Map.put(settings, :allow_unix_sockets, []))

      {:ok, some} =
        SandboxPolicy.for_workspace(dir,
          platform: :linux,
          settings: Map.put(settings, :allow_unix_sockets, ["/run/docker.sock"])
        )

      {:ok, mac} =
        SandboxPolicy.for_workspace(dir,
          platform: :macos,
          settings: Map.put(settings, :allow_unix_sockets, ["/run/docker.sock"])
        )

      assert SandboxPolicy.scope(none).unix_sockets == :blocked
      assert SandboxPolicy.scope(none).pinned_paths == [Path.join(dir, ".git")]
      assert SandboxPolicy.scope(some).unix_sockets == :blocked

      {:ok, all} =
        SandboxPolicy.for_workspace(dir,
          platform: :linux,
          settings:
            Map.put(settings, :allow_unix_sockets, []) |> Map.put(:allow_all_unix_sockets, true)
        )

      assert SandboxPolicy.scope(all).unix_sockets == :any
      assert SandboxPolicy.scope(mac).unix_sockets == {:paths, ["/run/docker.sock"]}
    end
  end

  describe "SandboxDenial.annotate/4" do
    # An available backend on every host, so the check is about the text, not whether Bubblewrap runs here.
    @confined [backend: Minga.Test.PassthroughSandboxBackend, enabled: true]

    setup do
      %{policy: %SandboxPolicy{workspace: "/work"}}
    end

    test "appends the notice when a confined tool's failure shows a blocked write", %{
      policy: policy
    } do
      assert SandboxDenial.annotate(policy, 1, "cp: Read-only file system", @confined) =~
               "[sandbox:"
    end

    test "reads the error names Erlang prints as well as the C ones", %{policy: policy} do
      for {marker, kind} <- [
            {":econnrefused", :network},
            {":enetunreach", :network},
            {":erofs", :filesystem},
            {":eacces", :filesystem}
          ] do
        output = "** (MatchError) {:error, #{marker}}"

        assert %SandboxDenial{kind: ^kind, evidence: ^marker} =
                 SandboxDenial.classify(policy, 1, output)
      end
    end

    test "leaves an ordinary failure, a success and a missing policy alone", %{policy: policy} do
      assert SandboxDenial.annotate(policy, 1, "no such thing", @confined) ==
               "no such thing"

      assert SandboxDenial.annotate(policy, 0, "Read-only file system", @confined) ==
               "Read-only file system"

      assert SandboxDenial.annotate(nil, 1, "Read-only file system") == "Read-only file system"
    end
  end

  describe "Resolver.cached_unavailable_reason/1" do
    test "never probes: it says :unknown until a probe has run" do
      Availability.reset(Bubblewrap)
      on_exit(fn -> Availability.reset(Bubblewrap) end)

      assert Resolver.cached_unavailable_reason(backend: Bubblewrap, enabled: true) == :unknown
      assert Availability.cached(Bubblewrap) == :unknown

      Availability.status(Bubblewrap)

      assert {:ok, _reason} =
               Resolver.cached_unavailable_reason(backend: Bubblewrap, enabled: true)
    end

    test "is {:ok, nil} when the sandbox is off" do
      assert Resolver.cached_unavailable_reason(enabled: false) == {:ok, nil}
    end
  end
end
