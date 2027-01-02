defmodule Minga.Project.ConsentTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Consent
  alias Minga.Project.Sources
  alias Minga.UserPaths

  @moduletag :tmp_dir

  defp store_opts(%{tmp_dir: dir}) do
    [store_path: Path.join([dir, "data", "trusted-projects.json"]), broadcast?: false]
  end

  defp make_project(%{tmp_dir: dir}, name \\ "project") do
    root = Path.join(dir, name)
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    root
  end

  describe "default_store_path/0" do
    test "lives in UserPaths.data_dir(), never inside a project" do
      path = Consent.default_store_path()
      assert String.starts_with?(path, Path.expand(UserPaths.data_dir()))
      assert Path.basename(path) == "trusted-projects.json"
    end
  end

  describe "check/2, trust!/2, and untrust!/2" do
    test "empty projects require no prompt and write nothing to the trust store", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)

      assert {:ok, :empty, %{has_content?: false, items: []}} = Consent.check(root, opts)
      refute File.exists?(Keyword.fetch!(opts, :store_path))
    end

    test "untrusted projects report :never_trusted and never write files inside the project",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
      before_entries = File.ls!(root)

      assert {:untrusted, :never_trusted, inspection} = Consent.check(root, opts)
      assert inspection.has_content?
      assert Enum.any?(inspection.items, &(&1.category == :config and &1.title == ".minga.exs"))
      refute Consent.trusted?(root, opts)

      assert {:ok, canonical, digest} = Consent.trust!(root, opts)
      assert File.ls!(root) == before_entries
      assert {:ok, :trusted, %{digest: ^digest}} = Consent.check(root, opts)
      assert Consent.trusted?(root, opts)
      assert [%{root: ^canonical, hash: ^digest}] = Consent.list(opts)

      assert %File.Stat{mode: mode} = File.stat!(Keyword.fetch!(opts, :store_path))
      assert Bitwise.band(mode, 0o777) == 0o600
    end

    test "canonicalizes symlinks so symlinked and real paths share one trust record", ctx do
      root = make_project(ctx, "real_project")
      link = Path.join(ctx.tmp_dir, "link_project")
      File.ln_s!(root, link)
      File.write!(Path.join(root, "AGENTS.md"), "Follow style")
      opts = store_opts(ctx)

      assert {:ok, canonical, _digest} = Consent.trust!(link, opts)
      assert {:ok, ^canonical} = Minga.Project.Root.canonical_path(root)
      assert {:ok, :trusted, _} = Consent.check(root, opts)
      assert {:ok, :trusted, _} = Consent.check(link, opts)

      :ok = Consent.untrust!(link, opts)
      assert {:untrusted, :never_trusted, _} = Consent.check(root, opts)
    end

    test "re-prompts with :changed whenever .minga.exs, mcp.json, plugins, extensions, instructions, or skills change",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)

      File.mkdir_p!(Path.join([root, ".minga", "plugins", "demo"]))
      File.mkdir_p!(Path.join([root, "ext", "lib"]))
      File.mkdir_p!(Path.join(root, "scripts"))
      File.mkdir_p!(Path.join([root, ".agents", "skills", "custom"]))
      File.mkdir_p!(Path.join(root, "sub"))

      script = Path.join([root, "scripts", "srv.sh"])
      File.write!(script, "#!/bin/sh\necho v1\n")
      File.chmod!(script, 0o755)

      ext_file = Path.join([root, "ext", "lib", "ext.ex"])
      File.write!(ext_file, "defmodule DemoExt, do: :ok\n")

      plugin_file = Path.join([root, ".minga", "plugins", "demo", "plugin.json"])
      File.write!(plugin_file, ~s({"name":"demo"}))

      config_file = Path.join(root, ".minga.exs")
      File.write!(config_file, "use Minga.Config\nextension :demo_ext, path: \"ext\"\n")

      mcp_file = Path.join([root, ".minga", "mcp.json"])

      File.write!(
        mcp_file,
        ~s({"mcpServers":{"srv":{"command":"scripts/srv.sh","args":["--v1"],"env":{"A":"1"}}}})
      )

      agents_file = Path.join(root, "AGENTS.md")
      File.write!(agents_file, "Rule 1")

      sub_agents = Path.join([root, "sub", "AGENTS.md"])
      File.write!(sub_agents, "Sub rule 1")

      skill_file = Path.join([root, ".agents", "skills", "custom", "SKILL.md"])
      File.write!(skill_file, "---\nname: custom\ndescription: v1\n---\nDo v1")

      assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
      assert {:ok, :trusted, inspection} = Consent.check(root, opts)
      assert inspection.has_extensions_or_plugins?

      for {path, new_content} <- [
            {config_file,
             "use Minga.Config\nextension :demo_ext, path: \"ext\"\nset :tab_width, 4\n"},
            {ext_file, "defmodule DemoExt, do: :changed\n"},
            {mcp_file,
             ~s({"mcpServers":{"srv":{"command":"scripts/srv.sh","args":["--v2"],"env":{"A":"1"}}}})},
            {script, "#!/bin/sh\necho v2\n"},
            {plugin_file, ~s({"name":"demo","version":"2"})},
            {agents_file, "Rule 2"},
            {sub_agents, "Sub rule 2"},
            {skill_file, "---\nname: custom\ndescription: v2\n---\nDo v2"}
          ] do
        File.write!(path, new_content)
        assert {:untrusted, :changed, _} = Consent.check(root, opts)
        assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
        assert {:ok, :trusted, _} = Consent.check(root, opts)
      end
    end

    test "inspect_trust captures declared MCP command, args, env keys, and code roots without executing code",
         ctx do
      root = make_project(ctx)
      marker = Path.join(root, "executed_during_inspect")
      File.mkdir_p!(Path.join(root, ".minga"))

      File.write!(
        Path.join(root, ".minga.exs"),
        "use Minga.Config\nFile.write!(#{inspect(marker)}, \"ran\")\n"
      )

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"demo":{"command":"true","args":["--flag"],"env":{"TOKEN":"x"}}}})
      )

      assert {:ok, inspection} = Sources.inspect_trust(root)
      refute File.exists?(marker)

      mcp_item = Enum.find(inspection.items, &(&1.category == :mcp))
      assert mcp_item.title == "demo"
      assert mcp_item.detail =~ "true --flag"
      assert mcp_item.detail =~ "TOKEN"
    end

    test "corrupt trust store file fails closed as untrusted", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      store = Keyword.fetch!(opts, :store_path)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\n")

      File.mkdir_p!(Path.dirname(store))
      File.write!(store, "{not valid json")

      assert {:untrusted, :never_trusted, _} = Consent.check(root, opts)
    end

    test "trust!/2 rejects stale :expected_digest without writing to the store", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      config = Path.join(root, ".minga.exs")
      File.write!(config, "use Minga.Config\nset :tab_width, 2\n")

      assert {:untrusted, :never_trusted, %{digest: old_digest}} = Consent.check(root, opts)

      File.write!(config, "use Minga.Config\nset :tab_width, 8\n")
      assert {:untrusted, :never_trusted, %{digest: new_digest}} = Consent.check(root, opts)
      refute new_digest == old_digest

      assert {:error, {:stale_digest, canonical, ^new_digest}} =
               Consent.trust!(root, Keyword.put(opts, :expected_digest, old_digest))

      assert {:ok, ^canonical} = Minga.Project.Root.canonical_path(root)
      refute Consent.trusted?(root, opts)
      assert Consent.list(opts) == []
    end

    test "inspect_trust and trust!/2 fail closed when a code tree exceeds :entry_limit", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      plugin_dir = Path.join([root, ".minga", "plugins", "big_plugin"])
      File.mkdir_p!(plugin_dir)

      for i <- 1..4 do
        File.write!(Path.join(plugin_dir, "file_#{i}.ex"), "defmodule M#{i}, do: :ok\n")
      end

      limited_opts = Keyword.put(opts, :entry_limit, 4)

      assert {:ok, inspection} = Sources.inspect_trust(root, limited_opts)
      plugin_item = Enum.find(inspection.items, &(&1.category == :plugins))
      assert plugin_item.refused == nil

      tight_opts = Keyword.put(opts, :entry_limit, 3)

      assert {:ok, truncated_inspection} = Sources.inspect_trust(root, tight_opts)
      truncated_item = Enum.find(truncated_inspection.items, &(&1.category == :plugins))
      assert {:too_many_entries, _canon, 3} = truncated_item.refused
      assert truncated_item.detail =~ "holds more than 3 files and folders"

      assert {:error, {:too_many_entries, _canon, 3}} = Consent.trust!(root, tight_opts)
      refute Consent.trusted?(root, opts)
      assert Consent.list(opts) == []
    end

    test "inspect_trust returns refused items for missing or world-writable extension paths without raising",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)

      File.write!(
        Path.join(root, ".minga.exs"),
        ~s(use Minga.Config\nextension :missing_ext, path: "does_not_exist"\n)
      )

      assert {:ok, missing_inspection} = Sources.inspect_trust(root, opts)
      missing_item = Enum.find(missing_inspection.items, &(&1.category == :config))
      assert {:unreadable, _path, :enoent} = missing_item.refused
      assert is_binary(missing_item.detail)

      open_ext = Path.join(root, "open_ext")
      File.mkdir_p!(open_ext)
      File.chmod!(open_ext, 0o777)

      File.write!(
        Path.join(root, ".minga.exs"),
        ~s(use Minga.Config\nextension :open_ext, path: "open_ext"\n)
      )

      assert {:ok, open_inspection} = Sources.inspect_trust(root, opts)
      open_item = Enum.find(open_inspection.items, &(&1.category == :config))
      assert {:writable_by_others, _path} = open_item.refused
      assert open_item.detail =~ "anyone on this machine"
    end

    test "inspect_trust handles non-string MCP commands without raising", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      File.mkdir_p!(Path.join(root, ".minga"))

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"bad":{"command":123}}})
      )

      assert {:ok, inspection} = Sources.inspect_trust(root, opts)
      bad_item = Enum.find(inspection.items, &(&1.category == :mcp and &1.title == "bad"))
      assert {:unreadable, _path, {:invalid_command, 123}} = bad_item.refused
      assert bad_item.detail =~ "expected a non-empty string"
    end

    test "inspect_trust hashes local MCP executables declared via .minga.exs :agent_mcp_servers",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      scripts = Path.join(root, "scripts")
      exe = Path.join(scripts, "cfg_srv.sh")
      File.mkdir_p!(scripts)
      File.write!(exe, "#!/bin/sh\necho v1\n")
      File.chmod!(exe, 0o755)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        set :agent_mcp_servers, [%{name: "cfg_srv", command: "scripts/cfg_srv.sh"}]
        """
      )

      assert {:ok, inspection} = Sources.inspect_trust(root, opts)
      assert Enum.any?(inspection.items, &(&1.category == :mcp and &1.title == "cfg_srv"))

      assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
      assert {:ok, :trusted, _} = Consent.check(root, opts)

      File.write!(exe, "#!/bin/sh\necho v2\n")
      File.chmod!(exe, 0o755)
      assert {:untrusted, :changed, _} = Consent.check(root, opts)
    end

    test "inspect_trust hashes local MCP executables declared via mcp_server helper", ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      scripts = Path.join(root, "scripts")
      exe = Path.join(scripts, "helper_srv.sh")
      File.mkdir_p!(scripts)
      File.write!(exe, "#!/bin/sh\necho v1\n")
      File.chmod!(exe, 0o755)

      File.write!(
        Path.join(root, ".minga.exs"),
        """
        use Minga.Config
        mcp_server "helper_srv", command: "scripts/helper_srv.sh", args: ["--stdio"]
        """
      )

      assert {:ok, inspection} = Sources.inspect_trust(root, opts)
      assert Enum.any?(inspection.items, &(&1.category == :mcp and &1.title == "helper_srv"))

      assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
      assert {:ok, :trusted, _} = Consent.check(root, opts)

      File.write!(exe, "#!/bin/sh\necho v2\n")
      File.chmod!(exe, 0o755)
      assert {:untrusted, :changed, _} = Consent.check(root, opts)
    end

    test "hashes >16 MiB executables completely and refuses unreadable file-backed executables for both declaration forms",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      scripts = Path.join(root, "scripts")
      large_exe = Path.join(scripts, "large_srv")
      File.mkdir_p!(scripts)
      File.mkdir_p!(Path.join(root, ".minga"))

      offset = 17 * 1024 * 1024
      {:ok, fd} = File.open(large_exe, [:write, :binary, :raw])
      :ok = :file.pwrite(fd, offset, <<1>>)
      :ok = File.close(fd)
      File.chmod!(large_exe, 0o755)
      on_exit(fn -> File.chmod(large_exe, 0o755) end)

      for {label, setup_fn} <- [
            {"mcp.json",
             fn ->
               File.rm(Path.join(root, ".minga.exs"))

               File.write!(
                 Path.join([root, ".minga", "mcp.json"]),
                 ~s({"mcpServers":{"large_srv":{"command":"scripts/large_srv"}}})
               )
             end},
            {"mcp_server helper",
             fn ->
               File.rm(Path.join([root, ".minga", "mcp.json"]))

               File.write!(
                 Path.join(root, ".minga.exs"),
                 ~s(use Minga.Config\nmcp_server "large_srv", command: "scripts/large_srv"\n)
               )
             end}
          ] do
        setup_fn.()
        {:ok, fd} = File.open(large_exe, [:write, :read, :binary, :raw])
        :ok = :file.pwrite(fd, offset, <<1>>)
        :ok = File.close(fd)

        assert {:ok, inspection} = Sources.inspect_trust(root, opts)
        item = Enum.find(inspection.items, &(&1.category == :mcp and &1.title == "large_srv"))
        assert item.refused == nil, "expected #{label} >16 MiB binary to be hashed"

        assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
        assert {:ok, :trusted, _} = Consent.check(root, opts)

        # Flip one byte past 16 MiB: must invalidate consent.
        {:ok, fd} = File.open(large_exe, [:write, :read, :binary, :raw])
        :ok = :file.pwrite(fd, offset, <<2>>)
        :ok = File.close(fd)

        assert {:untrusted, :changed, _} = Consent.check(root, opts),
               "expected #{label} tail-byte edit past 16 MiB to invalidate consent"

        # Unreadable (execute-only) file-backed executable must be marked refused, never nil.
        File.chmod!(large_exe, 0o100)
        assert {:ok, refused_inspection} = Sources.inspect_trust(root, opts)

        refused_item =
          Enum.find(refused_inspection.items, &(&1.category == :mcp and &1.title == "large_srv"))

        assert {:unreadable, _path, :eacces} = refused_item.refused,
               "expected #{label} unreadable binary to be refused"

        File.chmod!(large_exe, 0o755)
      end
    end

    test "hashes readable system-owned absolute executables without refusing them as :not_yours",
         ctx do
      root = make_project(ctx)
      opts = store_opts(ctx)
      system_exe = System.find_executable("true")
      assert is_binary(system_exe)
      File.mkdir_p!(Path.join(root, ".minga"))

      File.write!(
        Path.join([root, ".minga", "mcp.json"]),
        ~s({"mcpServers":{"sys_srv":{"command":#{JSON.encode!(system_exe)}}}})
      )

      assert {:ok, inspection} = Sources.inspect_trust(root, opts)
      item = Enum.find(inspection.items, &(&1.category == :mcp and &1.title == "sys_srv"))
      assert item.refused == nil
      assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
      assert {:ok, :trusted, _} = Consent.check(root, opts)

      assert {:ok, digest} =
               Sources.executable_digest(system_exe, Minga.Project.Trust.current_user_id(),
                 root: root
               )

      assert is_binary(digest)
    end

    test "returns store errors instead of raising when store directory cannot be created", ctx do
      root = make_project(ctx)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
      blocking_file = Path.join(ctx.tmp_dir, "not-a-dir")
      File.write!(blocking_file, "blocker")
      store = Path.join(blocking_file, "trusted-projects.json")
      opts = [store_path: store, broadcast?: false]

      assert {:error, {:store_error, :enotdir}} = Consent.trust!(root, opts)
      assert {:error, :enotdir} = Consent.untrust!(root, opts)
    end

    test "does not chmod an existing unwritable store directory back to writable", ctx do
      root = make_project(ctx)
      File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")
      store_dir = Path.join(ctx.tmp_dir, "readonly-store")
      File.mkdir_p!(store_dir)
      store = Path.join(store_dir, "trusted-projects.json")
      opts = [store_path: store, broadcast?: false]

      assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
      assert Consent.trusted?(root, opts)

      File.chmod!(store_dir, 0o500)
      on_exit(fn -> File.chmod(store_dir, 0o700) end)

      assert {:error, :eacces} = Consent.untrust!(root, opts)
      assert Consent.trusted?(root, opts)
    end
  end
end
