defmodule MingaAgent.Tools.SandboxPolicyTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxPolicy

  describe "construction" do
    test "requires workspace" do
      assert_raise ArgumentError, ~r/\[:workspace\]/, fn ->
        struct!(SandboxPolicy, [])
      end
    end

    test "sets sensible defaults" do
      policy = %SandboxPolicy{workspace: "/tmp/project"}

      assert policy.workspace == "/tmp/project"
      assert policy.toolchain_paths == []
      assert policy.allow_network == false
      assert policy.extra_ro_binds == []
      assert policy.extra_rw_binds == []
      assert is_list(policy.env_allowlist)
      assert "PATH" in policy.env_allowlist
      assert "HOME" in policy.env_allowlist
    end

    test "accepts custom toolchain paths" do
      policy = %SandboxPolicy{workspace: "/tmp/project", toolchain_paths: ["/opt/homebrew"]}
      assert policy.toolchain_paths == ["/opt/homebrew"]
    end

    test "accepts network allowance" do
      policy = %SandboxPolicy{workspace: "/tmp/project", allow_network: true}
      assert policy.allow_network == true
    end

    test "accepts custom environment allowlist" do
      policy = %SandboxPolicy{workspace: "/tmp/project", env_allowlist: ["PATH", "GOROOT"]}
      assert policy.env_allowlist == ["PATH", "GOROOT"]
    end

    test "accepts extra read-only and read-write binds" do
      policy = %SandboxPolicy{
        workspace: "/tmp/project",
        extra_ro_binds: [{"/usr/local/go", "/usr/local/go"}],
        extra_rw_binds: [{"/tmp/build", "/tmp/build"}]
      }

      assert policy.extra_ro_binds == [{"/usr/local/go", "/usr/local/go"}]
      assert policy.extra_rw_binds == [{"/tmp/build", "/tmp/build"}]
    end
  end

  describe "default_env_allowlist/0" do
    test "returns the expected default variables" do
      allowlist = SandboxPolicy.default_env_allowlist()
      assert is_list(allowlist)
      assert "PATH" in allowlist
      assert "HOME" in allowlist
      assert "TERM" in allowlist
      assert "SHELL" in allowlist
    end
  end
end

defmodule MingaAgent.Tools.SandboxPolicyScopeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxPolicy

  setup do
    %{dir: Minga.Test.TempDir.create!()}
  end

  describe "for_workspace/2" do
    test "resolves the workspace through symlinks so the policy names the enforced directory", %{
      dir: dir
    } do
      real = Path.join(dir, "real")
      File.mkdir_p!(real)
      File.ln_s!(real, Path.join(dir, "alias"))

      assert {:ok, policy} = SandboxPolicy.for_workspace(Path.join(dir, "alias"))

      assert policy.workspace == SandboxPolicy.canonical_path(real)
    end

    test "refuses a workspace that is not a directory", %{dir: dir} do
      missing = Path.join(dir, "missing")

      assert {:error, {:invalid_workspace, ^missing}} = SandboxPolicy.for_workspace(missing)
    end

    test "defaults to read-write workspace, no network and no extra writable paths", %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir)
      scope = SandboxPolicy.scope(policy)

      assert scope.workspace_access == :read_write
      assert scope.network == false
      assert scope.write_paths == [policy.workspace | policy.device_paths]
    end

    test "a read-only workspace grants no write path", %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, workspace_access: :read_only)

      assert SandboxPolicy.scope(policy).write_paths == policy.device_paths
    end

    test "never exposes the home directory itself, only known toolchain roots", %{dir: dir} do
      home = Minga.Test.TempDir.create!()
      File.mkdir_p!(Path.join(home, ".asdf/installs"))
      File.mkdir_p!(Path.join(home, ".ssh"))
      File.mkdir_p!(Path.join(home, ".cargo/bin"))
      File.write!(Path.join(home, ".cargo/credentials.toml"), "token")
      File.mkdir_p!(Path.join(home, "Documents/bin"))

      path =
        Enum.join(
          [Path.join(home, ".asdf/shims"), Path.join(home, "Documents/bin"), "/usr/bin"],
          ":"
        )

      File.mkdir_p!(Path.join(home, ".asdf/shims"))

      {:ok, policy} = SandboxPolicy.for_workspace(dir, home: home, path: path)
      reads = SandboxPolicy.scope(policy).read_paths
      canonical_home = SandboxPolicy.canonical_path(home)

      assert Path.join(canonical_home, ".asdf") in reads
      assert Path.join(canonical_home, ".cargo/bin") in reads
      refute canonical_home in reads
      refute Path.join(canonical_home, ".ssh") in reads
      refute Path.join(canonical_home, ".cargo") in reads
      refute Path.join(canonical_home, "Documents/bin") in reads
    end

    test "protects the Git hooks and config of an ordinary repository", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, ".git/hooks"))

      {:ok, policy} = SandboxPolicy.for_workspace(dir)
      git = Path.join(policy.workspace, ".git")

      assert Path.join(git, "hooks") in policy.protected_paths
      assert Path.join(git, "config") in policy.protected_paths
    end

    test "a linked worktree gets its common Git directory as an explicit writable path, with hooks protected",
         %{dir: dir} do
      common = Path.join(dir, "main/.git")
      linked = Path.join(common, "worktrees/feature")
      work = Path.join(dir, "feature")
      File.mkdir_p!(Path.join(common, "hooks"))
      File.mkdir_p!(linked)
      File.mkdir_p!(work)
      File.write!(Path.join(linked, "commondir"), "../..\n")
      File.write!(Path.join(work, ".git"), "gitdir: #{linked}\n")

      {:ok, policy} = SandboxPolicy.for_workspace(work)
      scope = SandboxPolicy.scope(policy)
      canonical_common = SandboxPolicy.canonical_path(common)

      assert canonical_common in scope.write_paths
      assert Path.join(canonical_common, "hooks") in scope.read_only_paths
      assert Path.join(canonical_common, "config") in scope.read_only_paths
    end

    test "a read-only workspace does not gain write access through its Git directory", %{dir: dir} do
      common = Path.join(dir, "main/.git")
      linked = Path.join(common, "worktrees/f")
      work = Path.join(dir, "f")
      File.mkdir_p!(linked)
      File.mkdir_p!(work)
      File.write!(Path.join(linked, "commondir"), "../..\n")
      File.write!(Path.join(work, ".git"), "gitdir: #{linked}\n")

      {:ok, policy} = SandboxPolicy.for_workspace(work, workspace_access: :read_only)

      assert SandboxPolicy.scope(policy).write_paths == policy.device_paths
    end
  end

  describe "canonical_path/1" do
    test "resolves intermediate symlinks and keeps a not-yet-existing tail", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "real"))
      File.ln_s!("real", Path.join(dir, "link"))

      assert SandboxPolicy.canonical_path(Path.join(dir, "link/new/file")) ==
               Path.join(SandboxPolicy.canonical_path(dir), "real/new/file")
    end

    test "stops on a symlink loop instead of spinning", %{dir: dir} do
      File.ln_s!("b", Path.join(dir, "a"))
      File.ln_s!("a", Path.join(dir, "b"))

      assert is_binary(SandboxPolicy.canonical_path(Path.join(dir, "a")))
    end
  end
end
