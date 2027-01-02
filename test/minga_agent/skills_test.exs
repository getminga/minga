defmodule MingaAgent.SkillsTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Consent
  alias MingaAgent.Skills

  @moduletag :tmp_dir

  defp trust_opts(project_root, store_base) do
    store = Path.join(store_base, "trusted-projects.json")
    {:ok, _canon, _digest} = Consent.trust!(project_root, store_path: store, broadcast?: false)
    [store_path: store]
  end

  defp create_skill(dir, name, opts) do
    description = Keyword.get(opts, :description, "A test skill")
    activates_on = Keyword.get(opts, :activates_on, [])
    body = Keyword.get(opts, :body, "Skill instructions for #{name}.")

    activates_yaml =
      if activates_on == [] do
        ""
      else
        items = Enum.map_join(activates_on, "\n", &"  - #{&1}")
        "activates_on:\n#{items}\n"
      end

    skill_dir = Path.join(dir, name)
    File.mkdir_p!(skill_dir)

    content = """
    ---
    name: #{name}
    description: #{description}
    #{activates_yaml}---

    #{body}
    """

    File.write!(Path.join(skill_dir, "SKILL.md"), content)
    skill_dir
  end

  describe "parse_skill_file/2" do
    test "parses frontmatter and body", %{tmp_dir: dir} do
      create_skill(dir, "plan", description: "Plan mode", activates_on: ["plan", "scope"])
      path = Path.join([dir, "plan", "SKILL.md"])

      assert {:ok, skill} = Skills.parse_skill_file(path, :global)
      assert skill.name == "plan"
      assert skill.description == "Plan mode"
      assert skill.activates_on == ["plan", "scope"]
      assert skill.instructions =~ "Skill instructions for plan"
      assert skill.source == :global
    end

    test "uses directory name when name is missing from frontmatter", %{tmp_dir: dir} do
      skill_dir = Path.join(dir, "my-skill")
      File.mkdir_p!(skill_dir)

      File.write!(Path.join(skill_dir, "SKILL.md"), """
      ---
      description: A skill without a name field
      ---

      Instructions here.
      """)

      assert {:ok, skill} = Skills.parse_skill_file(Path.join(skill_dir, "SKILL.md"), :project)
      assert skill.name == "my-skill"
    end

    test "handles file without frontmatter", %{tmp_dir: dir} do
      skill_dir = Path.join(dir, "simple")
      File.mkdir_p!(skill_dir)

      File.write!(Path.join(skill_dir, "SKILL.md"), "Just instructions, no frontmatter.")

      assert {:ok, skill} = Skills.parse_skill_file(Path.join(skill_dir, "SKILL.md"), :global)
      assert skill.name == "simple"
      assert skill.instructions =~ "Just instructions"
    end
  end

  describe "discover/1" do
    test "discovers skills in a directory", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", description: "Plan mode")
      create_skill(skills_dir, "review", description: "Code review")

      project_root = dir
      # discover looks in .minga/skills under the project root
      skills = Skills.discover(project_root, trust_opts(project_root, dir))

      names = Enum.map(skills, & &1.name)
      assert "plan" in names
      assert "review" in names
    end

    test "returns empty list when no skills directory", %{tmp_dir: dir} do
      assert Skills.discover(dir, trust_opts(dir, dir)) == []
    end

    test "discovers skills in .agents/skills", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".agents/skills")
      create_skill(skills_dir, "minga-ux", description: "UX review")

      opts = trust_opts(dir, dir)
      skills = Skills.discover(dir, opts)
      assert [skill] = Enum.filter(skills, &(&1.name == "minga-ux"))
      assert skill.source == :project
      assert skill.description == "UX review"
      assert {:ok, ^skill} = Skills.find("minga-ux", dir, opts)
    end

    test "prefers .minga/skills over .agents/skills on name collision without duplicates", %{
      tmp_dir: dir
    } do
      create_skill(Path.join(dir, ".agents/skills"), "shared", description: "From .agents")
      create_skill(Path.join(dir, ".minga/skills"), "shared", description: "From .minga")

      create_skill(Path.join(dir, ".agents/skills"), "only-agents",
        description: "Only in .agents"
      )

      skills = Skills.discover(dir, trust_opts(dir, dir))
      shared = Enum.filter(skills, &(&1.name == "shared"))

      assert [winner] = shared
      assert winner.description == "From .minga"
      assert winner.path == Path.join(dir, ".minga/skills/shared/SKILL.md")
      assert Enum.any?(skills, &(&1.name == "only-agents"))
    end

    test "does not discover skills from an unrelated workspace", %{tmp_dir: dir} do
      other_root = Path.join(dir, "other")
      project_root = Path.join(dir, "project")
      File.mkdir_p!(project_root)
      create_skill(Path.join(other_root, ".agents/skills"), "other-only", description: "Other")

      assert :not_found = Skills.find("other-only", project_root, trust_opts(project_root, dir))
    end

    test "discovers repo's own minga-ux skill", _ctx do
      repo_root = File.cwd!()
      opts = [trusted?: true]
      assert {:ok, skill} = Skills.find("minga-ux", repo_root, opts)
      assert skill.name == "minga-ux"
      assert skill.source == :project
      assert skill.path == Path.join(repo_root, ".agents/skills/minga-ux/SKILL.md")
      assert Skills.summary(repo_root, opts) =~ "/skill:minga-ux"
    end

    test "skips project skills in .agents/skills and .minga/skills until project is trusted", %{
      tmp_dir: dir
    } do
      store = Path.join(dir, "trusted-projects.json")
      project = Path.join(dir, "project")
      File.mkdir_p!(project)
      create_skill(Path.join(project, ".agents/skills"), "proj-agents", description: "Agents")
      create_skill(Path.join(project, ".minga/skills"), "proj-minga", description: "Minga")

      assert Skills.discover(project, store_path: store) == []
      assert :not_found = Skills.find("proj-agents", project, store_path: store)
      assert :not_found = Skills.find("proj-minga", project, store_path: store)

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      names = project |> Skills.discover(store_path: store) |> Enum.map(& &1.name)
      assert "proj-agents" in names
      assert "proj-minga" in names
    end

    test "ignores symlinked skill directories and symlinked SKILL.md files even when project is trusted",
         %{tmp_dir: dir} do
      store = Path.join(dir, "trusted-projects.json")
      project = Path.join(dir, "project")
      outside = Path.join(dir, "outside")
      skills_root = Path.join(project, ".agents/skills")
      File.mkdir_p!(skills_root)
      File.mkdir_p!(outside)

      create_skill(skills_root, "regular-skill", description: "Regular")
      create_skill(outside, "linked-dir-skill", description: "Linked dir")

      File.ln_s!(
        Path.join(outside, "linked-dir-skill"),
        Path.join(skills_root, "linked-dir-skill")
      )

      linked_file_dir = Path.join(skills_root, "linked-file-skill")
      File.mkdir_p!(linked_file_dir)
      outside_file = Path.join(outside, "EXTERNAL_SKILL.md")

      File.write!(
        outside_file,
        "---\nname: linked-file-skill\ndescription: Linked file\n---\nExternal"
      )

      File.ln_s!(outside_file, Path.join(linked_file_dir, "SKILL.md"))

      {:ok, _canon, _digest} = Consent.trust!(project, store_path: store, broadcast?: false)

      assert {:ok, inspection} = Minga.Project.Sources.inspect_trust(project)
      skill_titles = for %{category: :skills, title: title} <- inspection.items, do: title
      assert skill_titles == [".agents/skills/regular-skill"]

      names = project |> Skills.discover(store_path: store) |> Enum.map(& &1.name)
      assert names == ["regular-skill"]

      assert {:error, :symlink_not_allowed} =
               Skills.parse_skill_file(Path.join(linked_file_dir, "SKILL.md"), :project)
    end
  end

  describe "find/2" do
    test "finds a skill by name", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", description: "Plan mode")

      assert {:ok, skill} = Skills.find("plan", dir, trust_opts(dir, dir))
      assert skill.name == "plan"
    end

    test "returns :not_found for unknown skill", %{tmp_dir: dir} do
      assert :not_found = Skills.find("nonexistent", dir, trust_opts(dir, dir))
    end
  end

  describe "auto_activate/2" do
    test "matches keywords in user text", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", activates_on: ["plan", "scope", "design"])
      create_skill(skills_dir, "review", activates_on: ["review", "pr"])

      all_skills = Skills.discover(dir, trust_opts(dir, dir))

      matches = Skills.auto_activate(all_skills, "Let's plan the new feature")
      assert Enum.count(matches) == 1
      assert hd(matches).name == "plan"
    end

    test "case insensitive matching", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", activates_on: ["Plan"])

      all_skills = Skills.discover(dir, trust_opts(dir, dir))
      matches = Skills.auto_activate(all_skills, "let's plan")
      assert Enum.count(matches) == 1
    end

    test "does not match partial words", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", activates_on: ["plan"])

      all_skills = Skills.discover(dir, trust_opts(dir, dir))
      matches = Skills.auto_activate(all_skills, "airplane")
      assert matches == []
    end

    test "skips skills without activates_on", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "manual", activates_on: [])

      all_skills = Skills.discover(dir, trust_opts(dir, dir))
      matches = Skills.auto_activate(all_skills, "anything goes")
      assert matches == []
    end
  end

  describe "format_for_prompt/1" do
    test "returns nil for empty list" do
      assert Skills.format_for_prompt([]) == nil
    end

    test "formats active skills into prompt section", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")

      create_skill(skills_dir, "plan",
        description: "Plan mode",
        body: "Always scope before coding."
      )

      {:ok, skill} = Skills.find("plan", dir, trust_opts(dir, dir))
      result = Skills.format_for_prompt([skill])

      assert result =~ "## Active Skills"
      assert result =~ "### Skill: plan"
      assert result =~ "Always scope before coding."
    end
  end

  describe "summary/1" do
    test "shows available skills", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")
      create_skill(skills_dir, "plan", description: "Plan mode", activates_on: ["plan"])

      result = Skills.summary(dir, trust_opts(dir, dir))
      assert result =~ "Available skills"
      assert result =~ "/skill:plan"
      assert result =~ "Plan mode"
      assert result =~ "auto: plan"
    end

    test "shows message when no skills found", %{tmp_dir: dir} do
      result = Skills.summary(dir, trust_opts(dir, dir))
      assert result =~ "No skills found"
    end
  end

  describe "@include references" do
    test "resolves relative file references in instructions", %{tmp_dir: dir} do
      skills_dir = Path.join(dir, ".minga/skills")

      skill_dir =
        create_skill(skills_dir, "with-ref", body: "@include extra.md\n\nMain instructions.")

      File.write!(Path.join(skill_dir, "extra.md"), "Extra content from referenced file.")

      {:ok, skill} = Skills.find("with-ref", dir, trust_opts(dir, dir))
      formatted = Skills.format_for_prompt([skill])

      assert formatted =~ "Extra content from referenced file."
      assert formatted =~ "Main instructions."
    end
  end
end
