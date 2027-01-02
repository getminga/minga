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

  defp store_opts(%{tmp_dir: dir}) do
    [store_path: Path.join(dir, "trusted-projects.json"), broadcast?: false]
  end

  test "saved rules load back, and saving the same rule twice keeps one", context do
    root = project(context)
    opts = store_opts(context)

    assert {:ok, [@network]} = ProjectRules.add(root, [@network], opts)
    assert {:ok, [@network, @writes]} = ProjectRules.add(root, [@writes, @network], opts)
    assert {:ok, [@network, @writes]} = ProjectRules.load(root, opts)

    assert %File.Stat{mode: mode} = File.stat!(ProjectRules.path(root))
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "remove and clear change only the rules file", context do
    root = project(context)
    opts = store_opts(context)
    {:ok, _} = ProjectRules.add(root, [@network, @writes], opts)

    assert {:ok, [@writes]} = ProjectRules.remove(root, @network, opts)
    assert {:ok, []} = ProjectRules.clear(root, opts)
    assert {:ok, []} = ProjectRules.load(root, opts)
  end

  test "a project whose configuration is not trusted has no rules and cannot save any", context do
    root = project(context)
    opts = store_opts(context)
    {:ok, _} = ProjectRules.add(root, [@network], opts)
    someone_else = [user_id: Trust.current_user_id() + 1] ++ opts

    assert {:ok, []} = ProjectRules.load(root, someone_else)
    refute ProjectRules.savable?(root, someone_else)
    assert {:error, {:not_yours, _}} = ProjectRules.add(root, [@writes], someone_else)

    File.chmod!(root, 0o777)
    assert {:ok, []} = ProjectRules.load(root, opts)
    refute ProjectRules.savable?(root, opts)
  end

  test "an untrusted project with pre-existing permissions.local.toml does not load rules until trusted",
       context do
    root = project(context)
    store = Path.join(context.tmp_dir, "trusted-projects.json")
    minga_dir = Path.join(root, ".minga")
    File.mkdir_p!(minga_dir)
    File.chmod!(minga_dir, 0o700)
    rules_file = ProjectRules.path(root)
    File.write!(rules_file, ProjectRules.encode([@network]))
    File.chmod!(rules_file, 0o600)

    assert {:ok, []} = ProjectRules.load(root, store_path: store)
    refute ProjectRules.savable?(root, store_path: store)
    assert {:error, :untrusted} = ProjectRules.add(root, [@writes], store_path: store)

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    assert {:ok, [@network]} = ProjectRules.load(root, store_path: store)
    assert ProjectRules.savable?(root, store_path: store)
  end

  test "add/3 fails when consent store cannot be persisted on first trust or refresh", context do
    root = project(context)
    blocking = Path.join(context.tmp_dir, "blocking-file")
    File.write!(blocking, "blocker")
    unwritable_store = Path.join(blocking, "trusted-projects.json")

    assert {:error, {:write_failed, {:store_error, :enotdir}}} =
             ProjectRules.add(root, [@network], store_path: unwritable_store)

    # Already-trusted project with an unwritable store directory must also report failure.
    root2 = Path.join(context.tmp_dir, "proj-refresh")
    File.mkdir_p!(root2)
    File.chmod!(root2, 0o700)
    store_dir = Path.join(context.tmp_dir, "ro-store-dir")
    File.mkdir_p!(store_dir)
    store = Path.join(store_dir, "trusted-projects.json")
    assert {:ok, [@network]} = ProjectRules.add(root2, [@network], store_path: store)

    File.chmod!(store_dir, 0o500)
    on_exit(fn -> File.chmod(store_dir, 0o700) end)

    assert {:error, {:write_failed, :eacces}} =
             ProjectRules.add(root2, [@writes], store_path: store)
  end

  test "a rules file anyone can write is refused, not read", context do
    root = project(context)
    opts = store_opts(context)
    {:ok, _} = ProjectRules.add(root, [@network], opts)
    File.chmod!(ProjectRules.path(root), 0o666)

    assert {:error, _refused} = ProjectRules.load(root, [trusted?: true] ++ opts)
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
