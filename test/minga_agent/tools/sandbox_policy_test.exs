defmodule MingaAgent.Tools.SandboxPolicyTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxPolicy

  describe "construction" do
    test "requires workspace" do
      assert_raise ArgumentError, ~r/\[:workspace\]/, fn ->
        struct!(SandboxPolicy, [])
      end
    end

    test "sets defaults: no network, no extra paths, credential-looking names excluded" do
      policy = %SandboxPolicy{workspace: "/tmp/project"}

      assert policy.allow_network == false
      assert policy.deny_read == []
      assert policy.allow_write == []
      assert policy.excluded_commands == []
      assert policy.env_exclude_patterns == ~w(KEY SECRET TOKEN)
    end
  end

  describe "child_env/1" do
    test "inherits the host environment minus names containing KEY, SECRET or TOKEN, case-insensitively" do
      host_env = %{
        "PATH" => "/usr/bin",
        "MINGA_POLICY_TEST_API_KEY" => "a",
        "minga_policy_test_Secret_thing" => "b",
        "MINGA_POLICY_TEST_PLAIN" => "c",
        "MINGA_POLICY_TEST_DENIED" => "d"
      }

      policy = %SandboxPolicy{
        workspace: "/tmp/p",
        host_env: host_env,
        env_deny: ["MINGA_POLICY_TEST_DENIED"]
      }

      env = Map.new(SandboxPolicy.child_env(policy))

      assert env["MINGA_POLICY_TEST_PLAIN"] == "c"
      assert env["PATH"]
      refute Map.has_key?(env, "MINGA_POLICY_TEST_API_KEY")
      refute Map.has_key?(env, "minga_policy_test_Secret_thing")
      refute Map.has_key?(env, "MINGA_POLICY_TEST_DENIED")
    end

    test "explicit env wins, even for an excluded name, and TMPDIR names the temp directory" do
      policy = %SandboxPolicy{
        workspace: "/tmp/p",
        scratch_paths: ["/tmp/minga-agent-9"],
        env: [{"GH_TOKEN", "explicit"}]
      }

      env = SandboxPolicy.child_env(policy)

      assert [{"GH_TOKEN", "explicit"} | _earlier] = Enum.reverse(env)
      assert {"TMPDIR", "/tmp/minga-agent-9"} in env
    end
  end

  describe "excluded_command?/2" do
    @policy %SandboxPolicy{
      workspace: "/tmp/p",
      excluded_commands: ["docker *", "npm run test", "git status"]
    }

    test "matches exact entries and prefix entries, with or without arguments" do
      assert SandboxPolicy.excluded_command?(@policy, "docker")
      assert SandboxPolicy.excluded_command?(@policy, "docker build .")
      assert SandboxPolicy.excluded_command?(@policy, "npm run test")
      refute SandboxPolicy.excluded_command?(@policy, "npm run test:unit")
      refute SandboxPolicy.excluded_command?(@policy, "dockerx build")
      refute SandboxPolicy.excluded_command?(@policy, "/usr/local/bin/docker build")
    end

    test "a compound command is excluded only when every part is covered" do
      assert SandboxPolicy.excluded_command?(@policy, "docker build . && git status")
      refute SandboxPolicy.excluded_command?(@policy, "docker build . && rm -rf /")
      refute SandboxPolicy.excluded_command?(@policy, "docker build . ; curl evil.example")
    end

    test "sudo, eval, cd, substitution, redirection and variable names stay sandboxed" do
      for command <- [
            "sudo docker run x",
            "eval docker run x",
            "cd /tmp && docker run x",
            "docker run $(whoami)",
            "docker run `id`",
            "docker run x > out.txt",
            "$CMD run x",
            "(docker run x)"
          ] do
        refute SandboxPolicy.excluded_command?(@policy, command), command
      end

      assert SandboxPolicy.excluded_command?(@policy, "docker run x 2>&1")
    end

    test "with no entries nothing is excluded" do
      refute SandboxPolicy.excluded_command?(%SandboxPolicy{workspace: "/tmp/p"}, "docker run x")
    end
  end
end

defmodule MingaAgent.Tools.SandboxPolicyScopeTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxPolicy

  # Policies built without explicit settings read `Minga.Config`, which routes to the server in
  # the caller's `:minga_config_options` process key; a private server keeps each test's settings its own.
  setup do
    options = start_supervised!({Minga.Config.Options, name: nil})
    Process.put(:minga_config_options, options)
    %{dir: Minga.Test.TempDir.create!(), options: options}
  end

  defp no_settings do
    %{
      deny_read: [],
      allow_read: [],
      allow_write: [],
      deny_write: [],
      allow_mach_lookup: [],
      allow_unix_sockets: [],
      excluded_commands: [],
      credential_env_vars: []
    }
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

    test "listening on localhost: always on Linux, on macOS only with allow_local_binding or the network",
         %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, settings: no_settings())

      {:ok, flagged} =
        SandboxPolicy.for_workspace(dir,
          settings: Map.put(no_settings(), :allow_local_binding, true)
        )

      assert flagged.allow_local_binding
      refute policy.allow_local_binding

      for {attrs, expected} <- [
            {%{platform: :linux}, true},
            {%{platform: :macos}, false},
            {%{platform: :macos, allow_local_binding: true}, true},
            {%{platform: :macos, allow_network: true}, true}
          ] do
        scoped = struct!(policy, attrs)
        assert SandboxPolicy.local_binding?(scoped) == expected, inspect(attrs)
        assert SandboxPolicy.scope(scoped).local_binding == expected, inspect(attrs)
      end
    end

    test "Minga reaches a confined listener only through a shared network", %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, settings: no_settings())

      for {attrs, command, expected} <- [
            {%{platform: :linux}, "mix phx.server", false},
            {%{platform: :linux, allow_network: true}, "mix phx.server", true},
            {%{platform: :linux, excluded_commands: ["mix phx.server"]}, "mix phx.server", true},
            {%{platform: :macos}, "mix phx.server", false},
            {%{platform: :macos, allow_local_binding: true}, "mix phx.server", true}
          ] do
        scoped = struct!(policy, attrs)
        assert SandboxPolicy.host_reaches_listener?(scoped, command) == expected, inspect(attrs)
      end
    end

    test "refuses a workspace that is not a directory", %{dir: dir} do
      missing = Path.join(dir, "missing")

      assert {:error, {:invalid_workspace, ^missing}} = SandboxPolicy.for_workspace(missing)
    end

    test "defaults to a read-write workspace, the temp directory, no network and no extra paths",
         %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, settings: no_settings())
      scope = SandboxPolicy.scope(policy)

      assert scope.workspace_access == :read_write
      assert scope.network == false
      assert scope.read_paths == ["/"]
      assert scope.hidden_paths == []
      assert scope.write_paths == [policy.workspace | policy.scratch_paths] ++ policy.device_paths
      assert [temp] = policy.scratch_paths
      assert Path.basename(temp) =~ ~r/^minga-agent(-\d+)?$/
    end

    test "a read-only workspace grants no workspace write path", %{dir: dir} do
      {:ok, policy} =
        SandboxPolicy.for_workspace(dir, workspace_access: :read_only, settings: no_settings())

      assert SandboxPolicy.scope(policy).write_paths ==
               policy.scratch_paths ++ policy.device_paths
    end

    test "credential files are readable by default: nothing is hidden unless the user denies it",
         %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, home: dir, settings: no_settings())

      assert policy.deny_read == []
      assert SandboxPolicy.scope(policy).read_paths == ["/"]
    end

    test "settings use Claude Code's prefixes: / absolute, ~/ home, ./ and bare paths the workspace",
         %{dir: dir} do
      home = Minga.Test.TempDir.create!()

      settings = %{
        no_settings()
        | deny_read: ["~/.ssh", "/etc/secret", "//etc/other"],
          allow_read: ["~/.ssh/known_hosts"],
          allow_write: ["./build", "cache/**", "*.log", "~/x/*"],
          deny_write: ["./vendor/"]
      }

      {:ok, policy} = SandboxPolicy.for_workspace(dir, home: home, settings: settings)
      h = SandboxPolicy.canonical_path(home)

      # Paths are canonical, and on macOS /etc is a symlink to /private/etc.
      etc = SandboxPolicy.canonical_path("/etc")
      assert policy.deny_read == [Path.join(h, ".ssh"), "#{etc}/secret", "#{etc}/other"]
      assert policy.allow_read == [Path.join(h, ".ssh/known_hosts")]

      assert policy.allow_write == [
               Path.join(policy.workspace, "build"),
               Path.join(policy.workspace, "cache")
             ]

      assert policy.deny_write == [Path.join(policy.workspace, "vendor")]
    end

    test "settings are read from the configured options when not given", %{
      dir: dir,
      options: options
    } do
      {:ok, true} = Minga.Config.Options.set(options, :agent_sandbox_enabled, true)

      {:ok, ["/etc/minga-test-denied"]} =
        Minga.Config.Options.set(options, :agent_sandbox_deny_read, ["/etc/minga-test-denied"])

      {:ok, policy} = SandboxPolicy.for_workspace(dir)
      denied = SandboxPolicy.canonical_path("/etc/minga-test-denied")
      assert policy.deny_read == [denied]
      assert SandboxPolicy.scope(policy).hidden_paths == [denied]
    end

    test "protects shell startup files, Minga configuration and Git hooks inside the workspace",
         %{dir: dir} do
      {:ok, policy} = SandboxPolicy.for_workspace(dir, settings: no_settings())

      for name <- ~w(.bashrc .zshrc .profile .zprofile .gitconfig .minga.exs .minga) do
        assert Path.join(policy.workspace, name) in policy.protected_paths, name
      end
    end

    test "protects the Git hooks and config of an ordinary repository", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, ".git/hooks"))

      {:ok, policy} = SandboxPolicy.for_workspace(dir)
      git = Path.join(policy.workspace, ".git")

      assert Path.join(git, "hooks") in policy.protected_paths
      assert Path.join(git, "config") in policy.protected_paths
    end

    test "a linked worktree is granted the shared Git directory, with hooks and config protected",
         %{dir: dir} do
      main = Path.join(dir, "main")
      File.mkdir_p!(main)
      git!(main, ["init", "-q", "."])
      git!(main, ["commit", "-q", "--allow-empty", "-m", "first"])
      git!(main, ["worktree", "add", "-q", "../feature", "-b", "feature"])
      work = Path.join(dir, "feature")

      {:ok, policy} = SandboxPolicy.for_workspace(work, settings: no_settings())
      scope = SandboxPolicy.scope(policy)
      common = SandboxPolicy.canonical_path(Path.join(main, ".git"))

      assert common in scope.write_paths
      refute SandboxPolicy.canonical_path(main) in scope.write_paths
      assert Path.join(common, "hooks") in scope.read_only_paths
      assert Path.join(common, "config") in scope.read_only_paths
      assert Path.join(SandboxPolicy.canonical_path(work), ".git") in scope.read_only_paths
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

      assert SandboxPolicy.scope(policy).write_paths ==
               policy.scratch_paths ++ policy.device_paths
    end

    test "protects deep directory-level AGENTS.md and writable sibling checkout sources matching ProtectedPaths",
         %{dir: dir} do
      main = Path.join(dir, "main")
      File.mkdir_p!(main)
      git!(main, ["init", "-q", "."])
      git!(main, ["commit", "-q", "--allow-empty", "-m", "first"])
      git!(main, ["worktree", "add", "-q", "../sibling", "-b", "sibling"])

      sibling = Path.join(dir, "sibling")
      deep_main = Path.join(main, "a/b/c/d/AGENTS.md")
      deep_sibling = Path.join(sibling, "apps/platform/services/billing/AGENTS.md")
      sibling_skills = Path.join(sibling, ".agents/skills")
      File.mkdir_p!(Path.dirname(deep_main))
      File.mkdir_p!(Path.dirname(deep_sibling))
      File.mkdir_p!(sibling_skills)
      File.write!(deep_main, "Deep main rules\n")
      File.write!(deep_sibling, "Deep sibling rules\n")
      File.write!(Path.join(sibling, "AGENTS.md"), "Sibling root rules\n")
      File.write!(Path.join(sibling, ".minga.exs"), "use Minga.Config\n")

      canon_main = SandboxPolicy.canonical_path(main)
      canon_sibling = SandboxPolicy.canonical_path(sibling)
      canon_deep_main = SandboxPolicy.canonical_path(deep_main)
      canon_deep_sibling = SandboxPolicy.canonical_path(deep_sibling)

      {:ok, base_policy} = SandboxPolicy.for_workspace(main, settings: no_settings())
      base_scope = SandboxPolicy.scope(base_policy)

      assert %{category: :agent_instructions} =
               Minga.Project.ProtectedPaths.classify(
                 "a/b/c/d/AGENTS.md",
                 project_root: canon_main
               )

      assert canon_deep_main in base_policy.protected_paths
      assert canon_deep_main in base_scope.read_only_paths

      widened = SandboxPolicy.widen(base_policy, %SandboxPolicy.Access{write_paths: [sibling]})
      widened_scope = SandboxPolicy.scope(widened)

      for expected <- [
            Path.join(canon_sibling, ".minga.exs"),
            Path.join(canon_sibling, ".minga"),
            Path.join(canon_sibling, "AGENTS.md"),
            canon_deep_sibling,
            Path.join(canon_sibling, ".agents/skills"),
            Path.join(canon_sibling, ".git")
          ] do
        assert expected in widened.protected_paths
        assert expected in widened_scope.read_only_paths
      end

      nested_plugin = Path.join(sibling, ".minga/plugins/custom")
      File.mkdir_p!(nested_plugin)
      canon_nested_plugin = SandboxPolicy.canonical_path(nested_plugin)

      nested_widened =
        SandboxPolicy.widen(base_policy, %SandboxPolicy.Access{write_paths: [nested_plugin]})

      assert Path.join(canon_sibling, ".minga") in nested_widened.protected_paths
      assert canon_nested_plugin in nested_widened.protected_paths
    end

    test "does not pin ordinary directories with no instructions so confined commands can rename them",
         %{dir: dir} do
      src_dir = Path.join(dir, "src")
      File.mkdir_p!(src_dir)
      File.write!(Path.join(src_dir, "app.ex"), "defmodule App, do: :ok\n")
      canon_src = SandboxPolicy.canonical_path(src_dir)

      {:ok, macos_policy} =
        SandboxPolicy.for_workspace(dir, platform: :macos, settings: no_settings())

      profile = MingaAgent.Tools.SandboxBackend.SandboxExec.build_profile(macos_policy)
      refute Path.join(canon_src, "AGENTS.md") in macos_policy.protected_paths
      refute profile =~ ~s|(literal "#{canon_src}")|
      # Regex still blocks writing AGENTS.md under src/ on macOS
      assert profile =~ "AGENTS\\.md"

      {:ok, linux_policy} =
        SandboxPolicy.for_workspace(dir, platform: :linux, settings: no_settings())

      bwrap_chunks =
        linux_policy
        |> MingaAgent.Tools.SandboxBackend.Bubblewrap.build_args()
        |> Enum.chunk_every(3, 1, :discard)

      refute Path.join(canon_src, "AGENTS.md") in linux_policy.protected_paths
      refute ["--ro-bind", canon_src, canon_src] in bwrap_chunks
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
