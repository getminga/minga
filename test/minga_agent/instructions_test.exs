defmodule MingaAgent.InstructionsTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Consent
  alias MingaAgent.Instructions

  @moduletag :tmp_dir

  defp trust_opts(dir) do
    store = Path.join(dir, "trusted-projects.json")
    {:ok, _canon, _digest} = Consent.trust!(dir, store_path: store, broadcast?: false)
    [store_path: store]
  end

  describe "discover/2" do
    test "a missing workspace root does not inspect cwd" do
      results = Instructions.discover(nil)

      refute Enum.any?(
               results,
               &(&1.label in ["Project Instructions", "Project Config Instructions"])
             )

      assert Instructions.summary(nil) =~ "~/.config/minga/AGENTS.md"
      refute Instructions.summary(nil) =~ "//AGENTS.md"
    end

    test "finds project root AGENTS.md", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "Project rules here")

      results = Instructions.discover(dir, nil, trust_opts(dir))
      assert Enum.count(results) == 1
      assert hd(results).label == "Project Instructions"
      assert hd(results).content == "Project rules here"
    end

    test "finds .minga/AGENTS.md", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, ".minga"))
      File.write!(Path.join([dir, ".minga", "AGENTS.md"]), "Config rules")

      results = Instructions.discover(dir, nil, trust_opts(dir))
      assert Enum.count(results) == 1
      assert hd(results).label == "Project Config Instructions"
    end

    test "finds both project root and .minga AGENTS.md", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "Root rules")
      File.mkdir_p!(Path.join(dir, ".minga"))
      File.write!(Path.join([dir, ".minga", "AGENTS.md"]), "Config rules")

      results = Instructions.discover(dir, nil, trust_opts(dir))
      assert Enum.count(results) == 2
      labels = Enum.map(results, & &1.label)
      assert "Project Instructions" in labels
      assert "Project Config Instructions" in labels
    end

    test "returns empty list when no files exist", %{tmp_dir: dir} do
      assert Instructions.discover(dir, nil, trust_opts(dir)) == []
    end

    test "finds directory-scoped AGENTS.md", %{tmp_dir: dir} do
      sub = Path.join([dir, "lib", "agent"])
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "AGENTS.md"), "Agent-specific rules")

      current_file = Path.join(sub, "some_file.ex")
      results = Instructions.discover(dir, current_file, trust_opts(dir))

      dir_results = Enum.filter(results, &String.starts_with?(&1.label, "Directory"))
      assert Enum.count(dir_results) == 1
      assert hd(dir_results).content == "Agent-specific rules"
    end

    test "directory-scoped discovery walks up to root", %{tmp_dir: dir} do
      # Create AGENTS.md at multiple levels
      lib = Path.join(dir, "lib")
      agent = Path.join(lib, "agent")
      File.mkdir_p!(agent)
      File.write!(Path.join(lib, "AGENTS.md"), "Lib rules")
      File.write!(Path.join(agent, "AGENTS.md"), "Agent rules")

      current_file = Path.join(agent, "foo.ex")
      results = Instructions.discover(dir, current_file, trust_opts(dir))

      dir_results = Enum.filter(results, &String.starts_with?(&1.label, "Directory"))
      assert Enum.count(dir_results) == 2
    end

    test "skips empty files", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "")
      assert Instructions.discover(dir, nil, trust_opts(dir)) == []
    end
  end

  describe "untrusted project isolation" do
    test "does not load project or directory-scoped AGENTS.md until explicitly trusted", %{
      tmp_dir: dir
    } do
      store = Path.join(dir, "trusted-projects.json")
      project = Path.join(dir, "repo")
      sub = Path.join([project, "lib"])
      File.mkdir_p!(Path.join(project, ".minga"))
      File.mkdir_p!(sub)
      File.write!(Path.join(project, "AGENTS.md"), "Root instructions")
      File.write!(Path.join([project, ".minga", "AGENTS.md"]), "Minga instructions")
      File.write!(Path.join(sub, "AGENTS.md"), "Subdir instructions")

      current_file = Path.join(sub, "app.ex")

      assert Instructions.discover(project, current_file, store_path: store) == []
      assert Instructions.assemble(project, current_file, store_path: store) == nil
      assert Instructions.summary(project, current_file, store_path: store) =~ "until you trust"

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      results = Instructions.discover(project, current_file, store_path: store)
      assert [_, _, _] = results

      # Modifying AGENTS.md invalidates consent and blocks loading again.
      File.write!(Path.join(project, "AGENTS.md"), "Tampered instructions")
      assert Instructions.discover(project, current_file, store_path: store) == []
    end

    test "skips AGENTS.md in skipped dirs, CACHEDIR.TAG dirs, symlinked subdirs, and sibling prefix matches",
         %{tmp_dir: dir} do
      store = Path.join(dir, "trusted-projects.json")
      project = Path.join(dir, "proj")
      sibling = Path.join(dir, "proj2")
      outside = Path.join(dir, "outside")
      node_mod = Path.join([project, "node_modules", "pkg"])
      cached = Path.join([project, "cache_dir"])
      linked = Path.join([project, "linked_sub"])
      safe_sub = Path.join([project, "lib"])

      for d <- [sibling, outside, node_mod, cached, safe_sub] do
        File.mkdir_p!(d)
      end

      File.ln_s!(outside, linked)
      File.write!(Path.join(project, "AGENTS.md"), "Root rule")
      File.write!(Path.join(safe_sub, "AGENTS.md"), "Safe lib rule")
      File.write!(Path.join(sibling, "AGENTS.md"), "Sibling rule")
      File.write!(Path.join(outside, "AGENTS.md"), "Symlinked outside rule")
      File.write!(Path.join(node_mod, "AGENTS.md"), "Node modules rule")

      File.write!(
        Path.join(cached, "CACHEDIR.TAG"),
        "Signature: 8a477f597d28d172789f06886806bc55\n"
      )

      File.write!(Path.join(cached, "AGENTS.md"), "Cached dir rule")

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      for blocked_file <- [
            Path.join(sibling, "file.ex"),
            Path.join(linked, "file.ex"),
            Path.join(node_mod, "index.js"),
            Path.join(cached, "data.txt")
          ] do
        results = Instructions.discover(project, blocked_file, store_path: store)
        assert Enum.map(results, & &1.content) == ["Root rule"]
      end

      safe_results =
        Instructions.discover(project, Path.join(safe_sub, "app.ex"), store_path: store)

      assert Enum.map(safe_results, & &1.content) == ["Root rule", "Safe lib rule"]
    end
  end

  describe "assemble/2" do
    test "returns nil when no files found", %{tmp_dir: dir} do
      assert Instructions.assemble(dir, nil, trust_opts(dir)) == nil
    end

    test "returns assembled content with section headers", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "Use tabs not spaces")

      result = Instructions.assemble(dir, nil, trust_opts(dir))
      assert result =~ "## Project Instructions"
      assert result =~ "Use tabs not spaces"
    end

    test "multiple files are separated by headers", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "Root rules")
      File.mkdir_p!(Path.join(dir, ".minga"))
      File.write!(Path.join([dir, ".minga", "AGENTS.md"]), "Config rules")

      result = Instructions.assemble(dir, nil, trust_opts(dir))
      assert result =~ "## Project Instructions"
      assert result =~ "## Project Config Instructions"
      assert result =~ "Root rules"
      assert result =~ "Config rules"
    end
  end

  describe "summary/2" do
    test "shows no files message when none found", %{tmp_dir: dir} do
      result = Instructions.summary(dir, nil, trust_opts(dir))
      assert result =~ "No instruction files found"
    end

    test "lists found files with sizes", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "AGENTS.md"), "Some content here")

      result = Instructions.summary(dir, nil, trust_opts(dir))
      assert result =~ "Loaded 1 instruction file:"
      assert result =~ "✓ Project Instructions"
      assert result =~ "chars"
    end
  end
end
