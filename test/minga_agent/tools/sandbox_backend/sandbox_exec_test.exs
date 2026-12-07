defmodule MingaAgent.Tools.SandboxBackend.SandboxExecTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  describe "wrap_argv/2" do
    test "produces a sandbox-exec invocation with inline profile" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project"}
      assert {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/sh", "-c", "make build"])

      assert ["/usr/bin/sandbox-exec", "-p" | _rest] = argv
      assert Enum.take(argv, -3) == ["/bin/sh", "-c", "make build"]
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
      profile = SandboxExec.build_profile(policy)

      assert profile =~ "(deny default)"
      refute profile =~ "allow network"
    end

    test "grants network when the policy allows it" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project", allow_network: true}
      assert SandboxExec.build_profile(policy) =~ "(allow network* system-socket)"
    end
  end

  describe "build_profile/1 Unix sockets" do
    test "allows nothing by default, and only the listed paths (or sockets inside them) when the policy names them" do
      none = SandboxExec.build_profile(%SandboxPolicy{workspace: "/Users/dev/project"})
      refute none =~ "unix-socket"

      listed =
        SandboxExec.build_profile(%SandboxPolicy{
          workspace: "/Users/dev/project",
          allow_unix_sockets: ["/var/run/docker.sock"]
        })

      socket = SandboxPolicy.canonical_path("/var/run/docker.sock")

      assert listed =~
               ~s|(allow network-outbound (remote unix-socket (subpath "#{socket}")))|

      assert listed =~ ~s|(allow network-bind (local unix-socket (subpath "#{socket}")))|
    end
  end

  describe "wrap_argv/2 environment" do
    test "points TMPDIR at the per-user temp directory and creates it" do
      workspace = Minga.Test.TempDir.create!()
      {:ok, policy} = SandboxPolicy.for_workspace(workspace, platform: :macos)
      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/true"])
      [temp] = policy.scratch_paths

      assert "TMPDIR=#{temp}" in argv
      assert File.dir?(temp)
      refute String.starts_with?(temp, policy.workspace)
    end

    test "does not set GIT_CONFIG_GLOBAL, so Git reads the user's own configuration" do
      workspace = Minga.Test.TempDir.create!()
      {:ok, policy} = SandboxPolicy.for_workspace(workspace, platform: :macos)
      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/usr/bin/git", "status"])

      refute Enum.any?(argv, &String.starts_with?(&1, "GIT_CONFIG_GLOBAL="))
    end

    test "explicit env overrides the defaults" do
      workspace = Minga.Test.TempDir.create!()

      {:ok, policy} =
        SandboxPolicy.for_workspace(workspace, env: [{"TMPDIR", "/custom/"}], platform: :macos)

      {:ok, argv} = SandboxExec.wrap_argv(policy, ["/bin/true"])

      tmpdirs = Enum.filter(argv, &String.starts_with?(&1, "TMPDIR="))
      assert ["TMPDIR=/custom/" | _earlier] = Enum.reverse(tmpdirs)
    end
  end

  describe "build_profile/1" do
    # The platform fields are the policy's, so a macOS policy is built with them, not read from the host.
    defp mac_policy(attrs \\ []) do
      struct!(
        %SandboxPolicy{
          workspace: "/Users/dev/project",
          scratch_paths: ["/private/var/folders/xx/T/minga-agent-501"],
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

    test "reads everything by default, as Claude Code and Codex do" do
      profile = SandboxExec.build_profile(mac_policy())

      assert profile =~ "(allow file-read*)"
      refute profile =~ "(deny file-read*"
    end

    test "deny_read refuses a path and allow_read re-opens a path inside it, in that order" do
      profile =
        SandboxExec.build_profile(
          mac_policy(deny_read: ["/Users/dev/.ssh"], allow_read: ["/Users/dev/.ssh/known_hosts"])
        )

      deny = ~s|(deny file-read* (subpath "/Users/dev/.ssh"))|
      allow = ~s|(allow file-read* (subpath "/Users/dev/.ssh/known_hosts"))|

      assert profile =~ deny
      assert profile =~ allow
      [before_allow, _after] = String.split(profile, allow)
      assert before_allow =~ deny
    end

    test "writes go only to the workspace, the temp directory, devices and allow_write paths" do
      profile = SandboxExec.build_profile(mac_policy(allow_write: ["/Users/dev/cache"]))

      assert profile =~ ~s|(allow file-write*|
      assert profile =~ ~s|(subpath "/Users/dev/project")|
      assert profile =~ ~s|(subpath "/private/var/folders/xx/T/minga-agent-501")|
      assert profile =~ ~s|(subpath "/Users/dev/cache")|
      assert profile =~ ~s|(allow file-write-data (literal "/dev/null") (subpath "/dev/fd"))|
    end

    test "uses canonical paths for workspace" do
      profile = SandboxExec.build_profile(mac_policy(workspace: "/tmp/test-project"))

      if File.exists?("/private/tmp") do
        assert profile =~ "/private/tmp/test-project"
      end
    end

    test "allow_mach_lookup adds services; without it only the base list is allowed" do
      base = SandboxExec.build_profile(mac_policy())
      added = SandboxExec.build_profile(mac_policy(allow_mach_lookup: ["com.example.tool"]))

      refute base =~ "com.example.tool"
      assert added =~ ~s|(global-name "com.example.tool")|
      assert added =~ ~s|(global-name "com.apple.logd")|
      refute added =~ "launchservicesd"
      refute added =~ "com.apple.SecurityServer"
    end

    test "allows network and DNS only when the policy allows network" do
      denied = SandboxExec.build_profile(mac_policy())
      allowed = SandboxExec.build_profile(mac_policy(allow_network: true))

      refute denied =~ "network"
      assert allowed =~ "(allow network* system-socket)"
      assert allowed =~ ~s|(global-name "com.apple.dnssd.service")|
    end

    test "allow_local_binding allows only listening on localhost, and only while the network is off" do
      bind = ~s|(allow network-bind (local ip "localhost:*"))|
      inbound = ~s|(allow network-inbound (local ip "localhost:*"))|
      on = SandboxExec.build_profile(mac_policy(allow_local_binding: true))

      assert on =~ bind
      assert on =~ inbound
      refute on =~ "network-outbound"
      refute on =~ "network*"
      refute SandboxExec.build_profile(mac_policy()) =~ "localhost"

      with_network =
        SandboxExec.build_profile(mac_policy(allow_network: true, allow_local_binding: true))

      refute with_network =~ bind
      assert with_network =~ "(allow network* system-socket)"
    end

    test "protected and deny_write paths are unwritable and come after every write allow" do
      policy =
        mac_policy(
          protected_paths: ["/Users/dev/project/.git/hooks", "/Users/dev/project/.zshrc"],
          deny_write: ["/Users/dev/project/vendor"],
          allow_write: ["/Users/dev/cache"]
        )

      profile = SandboxExec.build_profile(policy)

      protect =
        ~s|(deny file-write* (subpath "/Users/dev/project/.git/hooks") (subpath "/Users/dev/project/.zshrc") (subpath "/Users/dev/project/vendor"))|

      assert profile =~ protect
      [before_protect, _after] = String.split(profile, protect)
      assert before_protect =~ ~s|(subpath "/Users/dev/project")|
      assert before_protect =~ ~s|(subpath "/Users/dev/cache")|
    end

    test "keeps .git and every directory above a protected or deny_write path in place, after every allow" do
      policy =
        mac_policy(
          protected_paths: ["/Users/dev/project/vendor/lib/.git/hooks"],
          deny_write: ["/Users/dev/project/conf/app.toml"],
          pinned_paths: ["/Users/dev/project/.git"]
        )

      profile = SandboxExec.build_profile(policy)

      [rule] = Regex.run(~r/\(deny file-write-unlink file-write-create[^\n]*\)/, profile)

      for path <- ~w(
            /Users/dev/project/.git /Users/dev/project/vendor/lib/.git /Users/dev/project/vendor/lib
            /Users/dev/project/vendor /Users/dev/project/conf /Users/dev/project /Users/dev /Users
          ) do
        assert rule =~ ~s|(literal "#{path}")|, path
      end

      # Only the directories themselves: files beside them can still be renamed and deleted.
      refute rule =~ "subpath"
      refute rule =~ ~s|(literal "/")|
      [_before, after_rule] = String.split(profile, rule)
      refute after_rule =~ "(allow"
    end

    test "keeps a read-denied path inside a writable directory in place, except what is re-opened inside it" do
      policy =
        mac_policy(
          deny_read: ["/Users/dev/project/secrets", "/Users/dev/.ssh"],
          allow_read: ["/Users/dev/project/secrets/public"]
        )

      profile = SandboxExec.build_profile(policy)

      assert profile =~
               ~s|(deny file-write-unlink (require-all (subpath "/Users/dev/project/secrets") (require-not (subpath "/Users/dev/project/secrets/public"))) (literal "/Users/dev/project")|

      # Outside every writable directory nothing can be renamed anyway.
      refute profile =~ ~s|file-write-unlink (subpath "/Users/dev/.ssh")|
    end

    test "nothing to keep in place adds no rule, and hid-control (TIOCSTI) is denied last" do
      profile = SandboxExec.build_profile(mac_policy())

      refute profile =~ "file-write-unlink"
      assert String.ends_with?(profile, "\n(deny hid-control)")
    end

    test "a read-only workspace is not writable" do
      profile = SandboxExec.build_profile(mac_policy(workspace_access: :read_only))

      refute profile =~ ~s|(subpath "/Users/dev/project")|
    end
  end
end
