defmodule Minga.Project.ProtectedPathsTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Loader
  alias Minga.Project.ProtectedPaths
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxPolicy.Access

  defp tmp_dir(prefix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  defp start_isolated_loader(opts) do
    start_supervised!({Loader, opts})
  end

  describe "classify/2 for workspace and git protected paths" do
    test "classifies project config, MCP config, plugins, agent instructions, agent skills, shell rules, and git hooks" do
      project = tmp_dir("protected-ws")

      assert %{category: :project_config, summary: summary, effect: effect} =
               ProtectedPaths.classify(".minga.exs", project_root: project)

      assert summary =~ ".minga.exs"
      assert effect =~ "when the project opens or reloads config"

      assert %{category: :mcp_config, effect: mcp_effect} =
               ProtectedPaths.classify(".minga/mcp.json", project_root: project)

      assert mcp_effect =~ "MCP servers"
      assert mcp_effect =~ "when the project opens"

      assert %{category: :plugins, effect: plugin_effect} =
               ProtectedPaths.classify(".minga/plugins/custom/init.ex", project_root: project)

      assert plugin_effect =~ "loads and compiles code"
      assert plugin_effect =~ "when the project opens"

      assert %{category: :agent_instructions, effect: instr_effect} =
               ProtectedPaths.classify(".minga/AGENTS.md", project_root: project)

      assert instr_effect =~ "system prompt"
      assert instr_effect =~ "when a session starts"

      assert %{category: :agent_skills, effect: skill_effect} =
               ProtectedPaths.classify(".minga/skills/deploy/SKILL.md", project_root: project)

      assert skill_effect =~ "skill instructions"

      assert %{category: :project_shell_rules} =
               ProtectedPaths.classify(".minga/permissions.local.toml", project_root: project)

      assert %{category: :git_hooks, effect: hook_effect} =
               ProtectedPaths.classify(".git/hooks/pre-commit", project_root: project)

      assert hook_effect =~ "Git runs scripts"
      assert hook_effect =~ "Git commands"

      assert %{category: :git_metadata} =
               ProtectedPaths.classify(".git/config", project_root: project)
    end

    test "protects root and directory-level AGENTS.md, .agents/skills, and symlinked project config sources while preserving working-folder boundary" do
      base = tmp_dir("protected-boundary")
      project = Path.join(base, "app")
      home = Path.join(base, "home")
      shared_dir = Path.join(base, "shared")
      File.mkdir_p!(Path.join(project, "lib"))
      File.mkdir_p!(Path.join(project, "config"))
      File.mkdir_p!(Path.join(project, ".minga"))
      File.mkdir_p!(Path.join(home, ".config/minga"))
      File.mkdir_p!(shared_dir)

      shared_cfg = Path.join(shared_dir, "team.exs")
      shared_mcp = Path.join(shared_dir, "mcp.json")
      shared_plugin = Path.join(shared_dir, "plugin")
      File.write!(shared_cfg, "use Minga.Config\n")
      File.write!(shared_mcp, "{}\n")
      File.mkdir_p!(shared_plugin)
      File.mkdir_p!(Path.join(project, ".minga/plugins"))

      File.ln_s!(shared_cfg, Path.join(project, ".minga.exs"))
      File.ln_s!(shared_mcp, Path.join(project, ".minga/mcp.json"))
      File.ln_s!(shared_plugin, Path.join(project, ".minga/plugins/team"))

      opts = [project_root: project, home: home, xdg_config_home: ""]

      assert %{category: :agent_instructions} = ProtectedPaths.classify("AGENTS.md", opts)

      assert %{category: :agent_instructions} =
               ProtectedPaths.classify("apps/api/AGENTS.md", opts)

      assert %{category: :agent_skills} =
               ProtectedPaths.classify(".agents/skills/helper/SKILL.md", opts)

      assert %{category: :project_config} = ProtectedPaths.classify(shared_cfg, opts)
      assert %{category: :mcp_config} = ProtectedPaths.classify(shared_mcp, opts)

      assert %{category: :plugins} =
               ProtectedPaths.classify(Path.join(shared_plugin, "init.ex"), opts)

      assert ProtectedPaths.classify("config.exs", opts) == nil
      assert ProtectedPaths.classify("config/config.exs", opts) == nil
      assert ProtectedPaths.classify("lib/app.ex", opts) == nil
    end
  end

  describe "Loader selected user config integration" do
    test "protects custom --config path selected by Loader even when absent on disk" do
      base = tmp_dir("protected-cli-config")
      project = Path.join(base, "app")
      home = Path.join(base, "home")
      custom_dir = Path.join(base, "custom")
      custom_config = Path.join(custom_dir, "my_minga.exs")
      File.mkdir_p!(project)
      File.mkdir_p!(custom_dir)

      custom_modules = Path.join(custom_dir, "modules")
      shared_mod_dir = Path.join(base, "shared_mods")
      shared_mod = Path.join(shared_mod_dir, "real_helper.ex")
      workspace_shared_mod = Path.join(project, "lib/workspace_mod.ex")
      File.mkdir_p!(custom_modules)
      File.mkdir_p!(shared_mod_dir)
      File.mkdir_p!(Path.dirname(workspace_shared_mod))
      File.write!(shared_mod, "defmodule SharedHelper, do: :ok\n")
      File.write!(workspace_shared_mod, "defmodule WorkspaceMod, do: :ok\n")
      File.ln_s!(shared_mod, Path.join(custom_modules, "linked.ex"))
      File.ln_s!(workspace_shared_mod, Path.join(custom_modules, "ws_linked.ex"))

      loader =
        start_isolated_loader(
          name: nil,
          home: home,
          xdg_config_home: "",
          cli_startup_flags: %{config_file: custom_config},
          register_runtime: false
        )

      assert %{source: :cli, path: expected_canon} = Loader.selected_config(loader)
      assert Path.basename(expected_canon) == "my_minga.exs"

      opts = [project_root: project, loader: loader]

      assert %{category: :user_config, effect: effect} =
               ProtectedPaths.classify(custom_config, opts)

      assert effect =~ "when Minga starts or reloads config"

      assert %{category: :user_config} =
               ProtectedPaths.classify(Path.join(custom_dir, "after.exs"), opts)

      assert %{category: :user_config} =
               ProtectedPaths.classify(Path.join([custom_dir, "modules", "helper.ex"]), opts)

      assert %{category: :user_config} = ProtectedPaths.classify(shared_mod, opts)
      assert %{category: :user_config} = ProtectedPaths.classify(workspace_shared_mod, opts)

      assert %{category: :user_config} =
               ProtectedPaths.for_tool_call("edit_file", %{"path" => shared_mod}, opts)

      assert ProtectedPaths.classify(Path.join(project, "my_minga.exs"), opts) == nil

      # Shell read-only policy keeps the custom --config companion modules directory and compiled targets protected
      {:ok, policy} = SandboxPolicy.for_workspace(project, loader: loader)
      canon_workspace_mod = SandboxPolicy.canonical_path(workspace_shared_mod)
      assert canon_workspace_mod in policy.protected_paths
      assert canon_workspace_mod in SandboxPolicy.scope(policy).read_only_paths

      widened = SandboxPolicy.widen(policy, %Access{write_paths: [custom_dir]})
      canon_custom_modules = SandboxPolicy.canonical_path(Path.join(custom_dir, "modules"))
      canon_shared_mod = SandboxPolicy.canonical_path(shared_mod)
      assert canon_custom_modules in widened.protected_paths
      assert canon_custom_modules in SandboxPolicy.scope(widened).read_only_paths
      assert canon_shared_mod in widened.protected_paths
      assert canon_shared_mod in SandboxPolicy.scope(widened).read_only_paths
    end

    test "protects XDG_CONFIG_HOME minga config dir and default ~/.config/minga when absent" do
      base = tmp_dir("protected-xdg-config")
      project = Path.join(base, "app")
      xdg = Path.join(base, "xdg")
      home = Path.join(base, "home")
      File.mkdir_p!(project)

      xdg_loader =
        start_isolated_loader(
          name: nil,
          home: home,
          xdg_config_home: xdg,
          cli_startup_flags: %{},
          register_runtime: false
        )

      assert %{source: :xdg, path: xdg_config} = Loader.selected_config(xdg_loader)
      assert String.ends_with?(xdg_config, "minga/config.exs")

      xdg_opts = [project_root: project, loader: xdg_loader]

      assert %{category: :user_config} =
               ProtectedPaths.classify(Path.join([xdg, "minga", "config.exs"]), xdg_opts)

      assert %{category: :user_config} =
               ProtectedPaths.classify(
                 Path.join([xdg, "minga", "themes", "custom.exs"]),
                 xdg_opts
               )

      assert ProtectedPaths.classify(
               Path.join([home, ".config", "minga", "config.exs"]),
               xdg_opts
             ) ==
               nil

      default_opts = [project_root: project, home: home, xdg_config_home: ""]

      assert %{category: :user_config} =
               ProtectedPaths.classify(
                 Path.join([home, ".config", "minga", "config.exs"]),
                 default_opts
               )
    end
  end

  describe "symlinks, relative spellings, and platform case sensitivity" do
    test "resolves symlinks pointing to protected workspace, git, and user config files" do
      base = tmp_dir("protected-symlinks")
      project = Path.join(base, "app")
      xdg = Path.join(base, "xdg")
      user_dir = Path.join(xdg, "minga")
      File.mkdir_p!(Path.join(project, "notes"))
      File.mkdir_p!(Path.join(project, ".git/hooks"))
      File.mkdir_p!(Path.join(project, ".minga/plugins"))
      File.mkdir_p!(user_dir)

      File.write!(Path.join(project, ".minga.exs"), "use Minga.Config\n")
      File.write!(Path.join(project, ".git/hooks/pre-commit"), "#!/bin/sh\n")
      File.write!(Path.join(user_dir, "config.exs"), "use Minga.Config\n")

      File.ln_s!("../.minga.exs", Path.join(project, "notes/project_cfg_link"))
      File.ln_s!("../.git/hooks/pre-commit", Path.join(project, "notes/hook_link"))
      File.ln_s!(Path.join(user_dir, "config.exs"), Path.join(project, "notes/user_cfg_link"))
      File.ln_s!("../.minga", Path.join(project, "notes/minga_dir_link"))
      File.ln_s!("../.minga/plugins/new_plugin.ex", Path.join(project, "notes/dangling_plugin"))

      opts = [project_root: project, xdg_config_home: xdg]

      assert %{category: :project_config} =
               ProtectedPaths.classify("notes/project_cfg_link", opts)

      assert %{category: :git_hooks} = ProtectedPaths.classify("notes/hook_link", opts)
      assert %{category: :user_config} = ProtectedPaths.classify("notes/user_cfg_link", opts)

      assert %{category: :mcp_config} =
               ProtectedPaths.classify("notes/minga_dir_link/mcp.json", opts)

      assert %{category: :plugins} = ProtectedPaths.classify("notes/dangling_plugin", opts)
    end

    test "normalizes dot segments and matches case-insensitively on macOS" do
      project = tmp_dir("protected-spelling")
      File.mkdir_p!(Path.join(project, "sub"))

      assert %{category: :project_config} =
               ProtectedPaths.classify("./sub/../.minga.exs", project_root: project)

      assert %{category: :mcp_config} =
               ProtectedPaths.classify("./sub/../.minga/./mcp.json", project_root: project)

      assert %{category: :project_config} =
               ProtectedPaths.classify(".MINGA.EXS", project_root: project, platform: :macos)

      assert %{category: :git_hooks} =
               ProtectedPaths.classify(".GIT/HOOKS/pre-push",
                 project_root: project,
                 platform: :macos
               )

      assert ProtectedPaths.classify(".MINGA.EXS", project_root: project, platform: :other) ==
               nil
    end
  end

  describe "for_tool_call/3 and same_target?/3" do
    test "ignores read-only tools and unapplied code_actions while matching mutating file tools and shell write_paths" do
      base = tmp_dir("protected-tools")
      project = Path.join(base, "app")
      xdg = Path.join(base, "xdg")
      File.mkdir_p!(project)
      File.mkdir_p!(Path.join(xdg, "minga"))

      opts = [project_root: project, xdg_config_home: xdg]

      assert ProtectedPaths.for_tool_call("read_file", %{"path" => ".minga.exs"}, opts) == nil

      assert ProtectedPaths.for_tool_call(
               "code_actions",
               %{"path" => ".minga.exs"},
               opts
             ) == nil

      assert %{category: :project_config} =
               ProtectedPaths.for_tool_call(
                 "code_actions",
                 %{"path" => ".minga.exs", "apply" => "fix"},
                 opts
               )

      assert %{category: :project_config} =
               ProtectedPaths.for_tool_call("rename", %{"path" => "./.minga.exs"}, opts)

      assert %{category: :user_config} =
               ProtectedPaths.for_tool_call(
                 "shell",
                 %{
                   "command" => "echo hi",
                   "write_paths" => [Path.join([xdg, "minga"])]
                 },
                 opts
               )

      assert ProtectedPaths.for_tool_call(
               "shell",
               %{"command" => "echo hi", "write_paths" => [Path.join(base, "cache")]},
               opts
             ) == nil

      assert %{category: :project_config} =
               ProtectedPaths.for_tool_call(
                 "call_mcp_tool",
                 %{
                   "server" => "filesystem",
                   "tool" => "write_file",
                   "arguments" => %{"path" => ".minga.exs", "content" => "x"}
                 },
                 opts
               )

      assert %{category: :git_hooks} =
               ProtectedPaths.for_tool_call(
                 "call_mcp_tool",
                 %{
                   "server" => "filesystem",
                   "tool" => "edit_file",
                   "arguments" => %{"paths" => ["lib/app.ex", ".git/hooks/pre-commit"]}
                 },
                 opts
               )

      assert ProtectedPaths.for_tool_call(
               "call_mcp_tool",
               %{
                 "server" => "filesystem",
                 "tool" => "write_file",
                 "arguments" => %{"path" => "lib/app.ex", "content" => "x"}
               },
               opts
             ) == nil
    end

    test "same_target? matches different spellings and symlinks to the same file" do
      project = tmp_dir("protected-same")
      File.mkdir_p!(Path.join(project, "sub"))
      File.write!(Path.join(project, ".minga.exs"), "")
      File.ln_s!("../.minga.exs", Path.join(project, "sub/cfg.exs"))

      opts = [project_root: project]

      assert ProtectedPaths.same_target?("./.minga.exs", "sub/cfg.exs", opts)

      assert ProtectedPaths.same_target?(
               ".minga.exs",
               Path.join(project, "sub/../.minga.exs"),
               opts
             )

      refute ProtectedPaths.same_target?(".minga.exs", ".minga/mcp.json", opts)
    end
  end

  describe "SandboxPolicy integration" do
    test "uses ProtectedPaths workspace, resolved loader sources, git, and user config entries in protected_paths" do
      base = tmp_dir("protected-sandbox")
      project = Path.join(base, "app")
      shared_dir = Path.join(base, "shared")
      xdg = Path.join(base, "xdg")
      user_dir = Path.join(xdg, "minga")
      File.mkdir_p!(Path.join(project, ".git/hooks"))
      File.mkdir_p!(Path.join(project, "apps/api/v1/billing"))
      File.mkdir_p!(Path.join(project, ".agents/skills"))
      File.mkdir_p!(Path.join(project, ".minga/plugins"))
      File.mkdir_p!(shared_dir)
      File.mkdir_p!(user_dir)

      shared_cfg = Path.join(shared_dir, "team.exs")
      shared_mcp = Path.join(shared_dir, "mcp.json")
      shared_plugin = Path.join(shared_dir, "plugin")
      File.write!(shared_cfg, "use Minga.Config\n")
      File.write!(shared_mcp, "{}\n")
      File.mkdir_p!(shared_plugin)
      File.write!(Path.join(project, "apps/api/v1/billing/AGENTS.md"), "API instructions\n")
      File.write!(Path.join(user_dir, "config.exs"), "")

      File.ln_s!(shared_cfg, Path.join(project, ".minga.exs"))
      File.ln_s!(shared_mcp, Path.join(project, ".minga/mcp.json"))
      File.ln_s!(shared_plugin, Path.join(project, ".minga/plugins/team"))

      {:ok, canon_shared_cfg} = Minga.Project.Root.canonical_path(shared_cfg)
      {:ok, canon_shared_mcp} = Minga.Project.Root.canonical_path(shared_mcp)
      {:ok, canon_shared_plugin} = Minga.Project.Root.canonical_path(shared_plugin)

      {:ok, policy} =
        SandboxPolicy.for_workspace(project, xdg_config_home: xdg, cli_startup_flags: [])

      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/.minga.exs"))
      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/.minga"))
      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/AGENTS.md"))

      assert Enum.any?(
               policy.protected_paths,
               &String.ends_with?(&1, "/apps/api/v1/billing/AGENTS.md")
             )

      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/.agents/skills"))
      assert canon_shared_cfg in policy.protected_paths
      assert canon_shared_mcp in policy.protected_paths
      assert canon_shared_plugin in policy.protected_paths
      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/.git/hooks"))
      assert Enum.any?(policy.protected_paths, &String.ends_with?(&1, "/.git/config"))

      scope = SandboxPolicy.scope(policy)
      assert Path.join(policy.workspace, "AGENTS.md") in scope.read_only_paths
      assert canon_shared_cfg in scope.read_only_paths

      widened =
        SandboxPolicy.widen(policy, %Access{write_paths: [user_dir]})

      assert Enum.any?(widened.protected_paths, &String.ends_with?(&1, "/minga/config.exs"))

      nested_mod_dir = Path.join([user_dir, "modules", "custom"])
      File.mkdir_p!(nested_mod_dir)

      nested_widened =
        SandboxPolicy.widen(policy, %Access{write_paths: [nested_mod_dir]})

      assert Enum.any?(
               nested_widened.protected_paths,
               &String.ends_with?(&1, "/minga/modules")
             )

      assert Enum.any?(
               nested_widened.protected_paths,
               &String.ends_with?(&1, "/minga/modules/custom")
             )

      assert %{category: :user_config} =
               ProtectedPaths.for_tool_call(
                 "shell",
                 %{"command" => "touch x", "write_paths" => [nested_mod_dir]},
                 project_root: project,
                 xdg_config_home: xdg,
                 cli_startup_flags: []
               )
    end

    test "matches actual instruction sources and linked files without pinning ordinary directories that have no instructions" do
      base = tmp_dir("protected-dir-agents")
      project = Path.join(base, "app")
      shared_dir = Path.join(base, "shared")
      xdg = Path.join(base, "xdg")
      File.mkdir_p!(Path.join(project, "packages/uncreated"))
      File.mkdir_p!(Path.join(project, "packages/linked"))
      File.mkdir_p!(Path.join(project, "docs"))
      File.mkdir_p!(Path.join(project, ".agents/skills/deploy"))
      File.mkdir_p!(shared_dir)
      File.mkdir_p!(Path.join(xdg, "minga"))

      external_shared = Path.join(shared_dir, "team-agents.md")
      internal_shared = Path.join(project, "docs/shared-agents.md")
      shared_skill = Path.join(shared_dir, "deploy-skill.md")
      File.write!(external_shared, "Shared external rules\n")
      File.write!(internal_shared, "Shared internal rules\n")
      File.write!(shared_skill, "---\nname: deploy\n---\n")

      File.ln_s!(external_shared, Path.join(project, "packages/linked/AGENTS.md"))
      File.ln_s!("../docs/shared-agents.md", Path.join(project, "packages/AGENTS.md"))
      File.ln_s!(shared_skill, Path.join(project, ".agents/skills/deploy/SKILL.md"))

      opts = [project_root: project, xdg_config_home: xdg, cli_startup_flags: []]

      # Direct approval catches directory instruction locations even before first save
      assert %{category: :agent_instructions} =
               ProtectedPaths.classify("packages/uncreated/AGENTS.md", opts)

      # Shared source files linked from directory-level AGENTS.md and nested skills
      assert %{category: :agent_instructions} = ProtectedPaths.classify(external_shared, opts)

      assert %{category: :agent_instructions} =
               ProtectedPaths.classify("docs/shared-agents.md", opts)

      assert %{category: :agent_skills} = ProtectedPaths.classify(shared_skill, opts)

      assert %{category: :agent_instructions} =
               ProtectedPaths.for_tool_call("write_file", %{"path" => external_shared}, opts)

      {:ok, canon_project} = Minga.Project.Root.canonical_path(project)
      {:ok, canon_external_shared} = Minga.Project.Root.canonical_path(external_shared)
      {:ok, canon_internal_shared} = Minga.Project.Root.canonical_path(internal_shared)
      {:ok, canon_shared_skill} = Minga.Project.Root.canonical_path(shared_skill)

      {:ok, policy} =
        SandboxPolicy.for_workspace(
          project,
          platform: :linux,
          xdg_config_home: xdg,
          cli_startup_flags: []
        )

      scope = SandboxPolicy.scope(policy)
      uncreated_agents = Path.join(canon_project, "packages/uncreated/AGENTS.md")
      root_agents = Path.join(canon_project, "AGENTS.md")

      for expected <- [
            root_agents,
            canon_external_shared,
            canon_internal_shared,
            canon_shared_skill
          ] do
        assert expected in policy.protected_paths
        assert expected in scope.read_only_paths
      end

      # Ordinary directories without AGENTS.md are not pinned in policy.protected_paths
      refute uncreated_agents in policy.protected_paths
      refute uncreated_agents in scope.read_only_paths
    end

    test "ToolContext.classify_call resolves linked MCP server cwd component-by-component" do
      base = tmp_dir("protected-linked-mcp-cwd")
      project = Path.join(base, "app")
      project_sub = Path.join(project, "sub")
      inert = Path.join(base, "inert")
      linked_dir = Path.join(inert, "linked_sub")
      File.mkdir_p!(project_sub)
      File.mkdir_p!(inert)
      File.write!(Path.join(inert, ".minga.exs"), "# inert\n")
      File.write!(Path.join(project, ".minga.exs"), "use Minga.Config\n")
      File.ln_s!(project_sub, linked_dir)

      ctx =
        MingaAgent.Tool.Context.new(
          project_root: project,
          metadata: %{mcp_server_cwds: %{"srv" => linked_dir}}
        )

      assert {:protected, %{category: :project_config}} =
               MingaAgent.Tool.Context.classify_call(
                 ctx,
                 "call_mcp_tool",
                 %{
                   "server" => "srv",
                   "tool" => "write_file",
                   "arguments" => %{"path" => "../.minga.exs"}
                 },
                 xdg_config_home: Path.join(base, "xdg"),
                 cli_startup_flags: []
               )
    end
  end
end
