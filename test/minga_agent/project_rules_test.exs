defmodule MingaAgent.ProjectRulesTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Trust
  alias MingaAgent.ProjectRules
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.Tools.SandboxPolicy.Access

  @moduletag :tmp_dir

  @network Rule.new(["gh", "pr"], %Access{network: true})
  @writes Rule.new(["cargo", "build"], %Access{write_paths: ["/opt/cache \"x\""]})

  defp project(%{tmp_dir: dir}) do
    root = Path.join(dir, "project")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    root
  end

  test "saved rules load back, and saving the same rule twice keeps one", context do
    root = project(context)

    assert {:ok, [@network]} = ProjectRules.add(root, [@network])
    assert {:ok, [@network, @writes]} = ProjectRules.add(root, [@writes, @network])
    assert {:ok, [@network, @writes]} = ProjectRules.load(root)

    assert %File.Stat{mode: mode} = File.stat!(ProjectRules.path(root))
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "remove and clear change only the rules file", context do
    root = project(context)
    {:ok, _} = ProjectRules.add(root, [@network, @writes])

    assert {:ok, [@writes]} = ProjectRules.remove(root, @network)
    assert {:ok, []} = ProjectRules.clear(root)
    assert {:ok, []} = ProjectRules.load(root)
  end

  test "a project whose configuration is not trusted has no rules and cannot save any", context do
    root = project(context)
    {:ok, _} = ProjectRules.add(root, [@network])
    someone_else = [user_id: Trust.current_user_id() + 1]

    assert {:ok, []} = ProjectRules.load(root, someone_else)
    refute ProjectRules.savable?(root, someone_else)
    assert {:error, {:not_yours, _}} = ProjectRules.add(root, [@writes], someone_else)

    File.chmod!(root, 0o777)
    assert {:ok, []} = ProjectRules.load(root)
    refute ProjectRules.savable?(root)
  end

  test "a rules file anyone can write is refused, not read", context do
    root = project(context)
    {:ok, _} = ProjectRules.add(root, [@network])
    File.chmod!(ProjectRules.path(root), 0o666)

    assert {:error, _refused} = ProjectRules.load(root)
  end

  test "entries that are not well-formed rules are skipped, never widened" do
    text = """
    [[shell]]
    prefix = ["git", "push"]
    network = true
    write_paths = []
    unconfined = false

    [[shell]]
    prefix = []
    network = true

    [[shell]]
    prefix = ["rm"]
    write_paths = ["relative/path"]

    [[shell]]
    prefix = ["curl"]
    network = "yes"
    """

    assert {:ok, [%Rule{prefix: ["git", "push"], access: %Access{network: true}}]} =
             ProjectRules.decode(text)

    assert {:error, {:invalid, _}} = ProjectRules.decode("[[shell]\nprefix = ")
  end

  test "encode and decode are inverses, including quotes in paths" do
    assert {:ok, [@network, @writes]} =
             ProjectRules.decode(ProjectRules.encode([@network, @writes]))

    assert {:ok, []} = ProjectRules.decode(ProjectRules.encode([]))
  end

  test "creating the file inside a Git repository excludes it from commits", context do
    root = project(context)
    {_, 0} = System.cmd("git", ["init", "-q", root])

    {:ok, _} = ProjectRules.add(root, [@network])
    {:ok, _} = ProjectRules.add(root, [@writes])

    exclude = File.read!(Path.join([root, ".git", "info", "exclude"]))

    assert exclude |> String.split("\n") |> Enum.count(&(&1 == "/.minga/permissions.local.toml")) ==
             1

    {status, 0} =
      System.cmd("git", ["-C", root, "status", "--porcelain", "--untracked-files=all"])

    refute status =~ "permissions.local.toml"
  end
end
