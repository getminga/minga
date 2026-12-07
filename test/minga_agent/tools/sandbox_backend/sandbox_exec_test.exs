defmodule MingaAgent.Tools.SandboxBackend.SandboxExecTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  describe "wrap_command/2" do
    test "produces a sandbox-exec invocation with inline profile" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project"}
      assert {:ok, wrapped} = SandboxExec.wrap_command(policy, "make build")

      assert wrapped =~ "'/usr/bin/sandbox-exec' '-p'"
      assert wrapped =~ "'/bin/sh' '-c' 'make build'"
    end

    test "clears the inherited environment" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project", env: [{"EXTRA", "1"}]}
      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/sh", "-c", "env"])

      assert ["/usr/bin/sandbox-exec", "-p", _profile, "/usr/bin/env", "-i" | rest] = argv
      assert "EXTRA=1" in rest
      assert Enum.take(rest, -3) == ["/bin/sh", "-c", "env"]
    end

    test "grants no network by default, so the deny-default profile refuses it" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project"}
      {:ok, wrapped} = SandboxExec.wrap_command(policy, "echo hi")

      assert wrapped =~ "(deny default)"
      refute wrapped =~ "allow network"
    end

    test "grants network when the policy allows it" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project", allow_network: true}
      {:ok, wrapped} = SandboxExec.wrap_command(policy, "curl example.com")

      assert wrapped =~ "(allow network* system-socket)"
    end
  end

  describe "wrap_argv/2 environment" do
    test "points temporary, config and cache directories at the workspace's private scratch directory" do
      workspace = Minga.Test.TempDir.create!()
      {:ok, policy} = SandboxPolicy.for_workspace(workspace, platform: :macos)
      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/true"])
      [scratch] = policy.scratch_paths

      assert "TMPDIR=#{scratch}/tmp/" in argv
      assert "XDG_CONFIG_HOME=#{scratch}/config" in argv
      assert "GIT_CONFIG_GLOBAL=/dev/null" in argv
      assert File.dir?(Path.join(scratch, "tmp"))
      refute String.starts_with?(scratch, policy.workspace)
    end

    test "explicit env overrides the scratch defaults" do
      workspace = Minga.Test.TempDir.create!()

      {:ok, policy} =
        SandboxPolicy.for_workspace(workspace, env: [{"TMPDIR", "/custom/"}], platform: :macos)

      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/true"])

      tmpdirs = Enum.filter(argv, &String.starts_with?(&1, "TMPDIR="))
      assert List.last(tmpdirs) == "TMPDIR=/custom/"
    end
  end

  describe "wrap_argv/2 Git configuration" do
    test "an isolated policy points global Git config at /dev/null, a host policy does not" do
      workspace = Minga.Test.TempDir.create!()
      {:ok, isolated} = SandboxPolicy.for_workspace(workspace, platform: :macos)

      {:ok, host} =
        SandboxPolicy.for_workspace(workspace,
          platform: :macos,
          git_config: :host,
          env: [{"XDG_CONFIG_HOME", "/Users/dev/.config"}]
        )

      {:ok, isolated_argv} = SandboxExec.wrap_argv(isolated, ["/usr/bin/git", "status"])
      {:ok, host_argv} = SandboxExec.wrap_argv(host, ["/usr/bin/git", "status"])

      assert "GIT_CONFIG_GLOBAL=/dev/null" in isolated_argv
      refute "GIT_CONFIG_GLOBAL=/dev/null" in host_argv

      # The scratch default comes first, so the policy's explicit location is the one that applies.
      assert List.last(Enum.filter(host_argv, &String.starts_with?(&1, "XDG_CONFIG_HOME="))) ==
               "XDG_CONFIG_HOME=/Users/dev/.config"
    end

    test "a host policy can read the Git configuration files it binds" do
      policy =
        mac_policy(
          git_config: :host,
          extra_ro_binds: [{"/Users/dev/dotfiles/gitconfig", "/Users/dev/.gitconfig"}]
        )

      profile = SandboxExec.build_profile(policy)
      assert profile =~ ~s|(subpath "/Users/dev/dotfiles/gitconfig")|
    end
  end

  describe "build_profile/1" do
    @scratch "/private/var/folders/xx/T/minga-agent-sandbox/abc"

    # The platform fields are the policy's, so a macOS policy is built with them, not read from the host.
    defp mac_policy(attrs \\ []) do
      struct!(
        %SandboxPolicy{
          workspace: "/Users/dev/project",
          platform_read_roots: ["/System", "/usr", "/dev", "/opt/homebrew"],
          hidden_paths: ["/opt/homebrew/var"],
          scratch_paths: [@scratch],
          device_paths: ["/dev/null", "/dev/fd"]
        },
        attrs
      )
    end

    test "denies by default and allows only listed services" do
      profile = SandboxExec.build_profile(mac_policy())

      assert profile =~ "(version 1)\n(deny default)"
      refute profile =~ "(allow default)"
      assert profile =~ ~s|(global-name "com.apple.system.opendirectoryd.libinfo")|
      refute profile =~ "launchservicesd"
      refute profile =~ "com.apple.dnssd.service"
    end

    test "allows workspace and scratch for read and write" do
      profile = SandboxExec.build_profile(mac_policy())

      assert profile =~
               ~s|(allow file-read-data file-read-xattr file-write* (subpath "/Users/dev/project"))|

      assert profile =~
               ~s|(allow file-read-data file-read-xattr file-write* (subpath "#{@scratch}"))|
    end

    test "takes the platform read roots, hidden paths and writable devices from the policy" do
      profile = SandboxExec.build_profile(mac_policy())

      assert profile =~ ~s|(subpath "/opt/homebrew")|
      assert profile =~ ~s|(deny file-read-data file-read-xattr (subpath "/opt/homebrew/var")|
      assert profile =~ ~s|(allow file-write-data (literal "/dev/null") (subpath "/dev/fd"))|

      bare = SandboxExec.build_profile(%SandboxPolicy{workspace: "/Users/dev/project"})
      refute bare =~ "/opt/homebrew"
      refute bare =~ "/System"
    end

    test "uses canonical paths for workspace" do
      profile = SandboxExec.build_profile(mac_policy(workspace: "/tmp/test-project"))

      if File.exists?("/private/tmp") do
        assert profile =~ "/private/tmp/test-project"
      end
    end

    test "allows network and DNS only when the policy allows network" do
      denied = SandboxExec.build_profile(mac_policy())
      allowed = SandboxExec.build_profile(mac_policy(allow_network: true))

      refute denied =~ "network"
      assert allowed =~ "(allow network* system-socket)"
      assert allowed =~ ~s|(global-name "com.apple.dnssd.service")|
    end

    test "includes extra read-only and read-write binds" do
      policy =
        mac_policy(
          extra_ro_binds: [{"/usr/local/go", "/usr/local/go"}],
          extra_rw_binds: [{"/Users/dev/cache", "/Users/dev/cache"}]
        )

      profile = SandboxExec.build_profile(policy)

      assert profile =~ ~s|(allow file-read-data file-read-xattr (subpath "/usr/local/go"))|

      assert profile =~
               ~s|(allow file-read-data file-read-xattr file-write* (subpath "/Users/dev/cache"))|
    end

    test "allows toolchain paths read-only and protects Git hooks after the workspace allow" do
      policy =
        mac_policy(
          toolchain_paths: ["/Users/dev/.asdf"],
          protected_paths: ["/Users/dev/project/.git/hooks"]
        )

      profile = SandboxExec.build_profile(policy)
      protect = ~s|(deny file-write* (subpath "/Users/dev/project/.git/hooks"))|

      assert profile =~ ~s|(allow file-read-data file-read-xattr (subpath "/Users/dev/.asdf"))|
      assert profile =~ protect
      [before_protect, _after] = String.split(profile, protect)
      assert before_protect =~ ~s|file-write* (subpath "/Users/dev/project")|
    end

    test "a read-only workspace is not writable" do
      profile = SandboxExec.build_profile(mac_policy(workspace_access: :read_only))

      assert profile =~ ~s|(allow file-read-data file-read-xattr (subpath "/Users/dev/project"))|
      refute profile =~ ~s|file-write* (subpath "/Users/dev/project")|
    end
  end
end
