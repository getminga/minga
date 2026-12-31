defmodule MingaAgent.Tools.RetainedSearchIgnoredRootTest do
  # Ignore-policy resolution runs real git processes and cannot run concurrently with other OS-process tests.
  use ExUnit.Case, async: false

  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStores
  alias MingaAgent.ArtifactSupervisor
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tools.Find
  alias MingaAgent.Tools.Grep

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "ignored roots return complete recoverable empty captures rather than plain text", %{
    tmp_dir: dir
  } do
    store = start_store(dir)
    ignored = Path.join(dir, "node_modules")
    File.mkdir_p!(ignored)
    File.write!(Path.join(ignored, "match.txt"), "needle\n")

    for {tool, pattern, name} <- [{Find, "*", "find"}, {Grep, "needle", "grep"}] do
      assert {:ok, %Output{} = output} =
               tool.capture(pattern, ignored, %{},
                 artifact_store: store,
                 capture_key: {:delivery, "ignored-root", name},
                 filter_root: ignored
               )

      assert output.capture == :complete
      assert output.reference.items == 0
      assert output.view == "No matches found."
      assert %Range{kind: :full, unit: :items, start: 0, count: 0, total: 0} = output.selection
      assert output.revision.scope == output.selection
      assert output.revision.sha256 == Reference.digest("")
      assert {:ok, %{bytes: ""}} = ArtifactStore.fetch(store, output.reference, output.selection)
    end
  end

  test "captured search and discovery retain matches while excluding ignored paths", %{
    tmp_dir: dir
  } do
    store = start_store(dir)
    project = Path.join(dir, "project")
    ignored = Path.join(project, "node_modules")
    File.mkdir_p!(ignored)
    assert {_output, 0} = System.cmd("git", ["init", "-q", project])
    File.write!(Path.join(project, "keep.txt"), "needle\n")
    File.write!(Path.join(ignored, "hidden.txt"), "needle\n")

    for {tool, pattern, name} <- [{Find, "*.txt", "find"}, {Grep, "needle", "grep"}] do
      assert {:ok, %Output{} = output} =
               tool.capture(pattern, project, %{},
                 artifact_store: store,
                 capture_key: {:delivery, "matching-root", name},
                 filter_root: project
               )

      assert output.capture == :complete
      assert output.reference.items == 1

      assert {:ok, %{bytes: bytes}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert bytes =~ "keep.txt"
      refute bytes =~ "hidden.txt"
      if tool == Grep, do: assert(bytes =~ ":1:needle")
    end
  end

  test "a storage-shortened search binds its revision to the retained item prefix", %{
    tmp_dir: dir
  } do
    store = start_store(dir)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    assert {_output, 0} = System.cmd("git", ["init", "-q", project])
    long_match = "needle " <> String.duplicate("x", 64 * 1_024)
    File.write!(Path.join(project, "match.txt"), "needle public\n" <> long_match <> "\n")

    opts = %{"glob" => "*.txt", "_max_output_bytes" => 10}

    assert {:error, %Output{} = output} =
             Grep.capture("needle", project, opts,
               artifact_store: store,
               capture_key: {:delivery, "short-search", "grep"}
             )

    assert output.capture == {:incomplete, :capture_byte_limit}

    assert %Range{kind: :captured_prefix, unit: :items, start: 0, count: 1, total: :unknown} =
             output.selection

    assert output.reference.items == 1
    assert output.view in ["match.txt:1:needle public", "./match.txt:1:needle public"]
    assert {:ok, %{bytes: bytes}} = ArtifactStore.fetch(store, output.reference, output.selection)
    assert bytes == output.view <> "\n"

    assert output.revision.source_kind == :query_snapshot

    assert output.revision.source_id ==
             JSON.encode!(["grep", "needle", project, %{"glob" => "*.txt"}])

    assert output.revision.scope == output.selection
    assert output.revision.sha256 == Reference.digest(bytes)
    assert output.revision.sha256 == output.reference.sha256
  end

  test "captured grep on an explicit file retains only that file's matches", %{tmp_dir: dir} do
    store = start_store(dir)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    assert {_output, 0} = System.cmd("git", ["init", "-q", project])
    File.write!(Path.join(project, ".gitignore"), "ignored.txt\ncafé.txt\n")
    File.write!(Path.join(project, ".rgignore"), "rgignored.txt\n")

    target = Path.join(project, "target.txt")
    adjacent = Path.join(project, "adjacent.txt")
    ignored = Path.join(project, "ignored.txt")
    rgignored = Path.join(project, "rgignored.txt")
    non_ascii_ignored = Path.join(project, "café.txt")
    File.write!(target, "alpha\nneedle\n")
    File.write!(adjacent, "needle\n")
    File.write!(ignored, "needle\n")
    File.write!(rgignored, "needle\n")
    File.write!(non_ascii_ignored, "needle\n")

    assert {:ok, %Output{} = hit} =
             Grep.capture("needle", target, %{},
               artifact_store: store,
               capture_key: {:delivery, "file-hit", "grep"},
               filter_root: target,
               sandbox_root: project
             )

    assert hit.capture == :complete
    assert hit.reference.items == 1
    assert {:ok, %{bytes: bytes}} = ArtifactStore.fetch(store, hit.reference, hit.selection)
    assert bytes == "target.txt:2:needle\n"

    assert {:ok, %Output{} = miss} =
             Grep.capture("absent", target, %{},
               artifact_store: store,
               capture_key: {:delivery, "file-miss", "grep"},
               filter_root: target,
               sandbox_root: project
             )

    assert miss.capture == :complete
    assert miss.reference.items == 0
    assert miss.view == "No matches found."

    ignored_cases = [
      {"file-ignored", ignored},
      {"file-non-ascii-ignored", non_ascii_ignored}
    ]

    ignored_cases =
      if System.find_executable("rg") do
        [{"file-rgignored", rgignored} | ignored_cases]
      else
        ignored_cases
      end

    for {label, file} <- ignored_cases do
      assert {:ok, %Output{} = skipped} =
               Grep.capture("needle", file, %{},
                 artifact_store: store,
                 capture_key: {:delivery, label, "grep"},
                 filter_root: file,
                 sandbox_root: project
               )

      assert skipped.capture == :complete
      assert skipped.reference.items == 0
      assert skipped.view == "No matches found."
    end

    assert {:ok, %Output{} = glob_miss} =
             Grep.capture("needle", target, %{"glob" => "*.ex"},
               artifact_store: store,
               capture_key: {:delivery, "file-glob-miss", "grep"},
               filter_root: target,
               sandbox_root: project
             )

    assert glob_miss.capture == :complete
    assert glob_miss.reference.items == 0
    assert glob_miss.view == "No matches found."
  end

  test "captured grep finds a valid case alias on a case-insensitive volume", %{tmp_dir: dir} do
    store = start_store(dir)
    project = Path.join(dir, "project")
    File.mkdir_p!(project)
    assert {_output, 0} = System.cmd("git", ["init", "-q", project])

    on_disk = Path.join(project, "README.md")
    alias_path = Path.join(project, "readme.md")
    File.write!(on_disk, "Title\nneedle\n")

    if File.exists?(alias_path) do
      assert {:ok, %Output{} = hit} =
               Grep.capture("needle", alias_path, %{},
                 artifact_store: store,
                 capture_key: {:delivery, "case-alias", "grep"},
                 filter_root: alias_path,
                 sandbox_root: project
               )

      assert hit.capture == :complete
      assert hit.reference.items == 1
      assert {:ok, %{bytes: bytes}} = ArtifactStore.fetch(store, hit.reference, hit.selection)

      if System.find_executable("rg") do
        assert bytes == "README.md:2:needle\n"

        assert {:ok, %Output{} = glob_hit} =
                 Grep.capture("needle", alias_path, %{"glob" => "README.*"},
                   artifact_store: store,
                   capture_key: {:delivery, "case-alias-glob", "grep"},
                   filter_root: alias_path,
                   sandbox_root: project
                 )

        assert glob_hit.capture == :complete
        assert glob_hit.reference.items == 1

        assert {:ok, %{bytes: glob_bytes}} =
                 ArtifactStore.fetch(store, glob_hit.reference, glob_hit.selection)

        assert glob_bytes == "README.md:2:needle\n"
      else
        assert String.downcase(bytes) == "readme.md:2:needle\n"
      end
    end
  end

  defp start_store(dir) do
    suffix = System.unique_integer([:positive])

    opts = [
      name: Module.concat(__MODULE__, "Supervisor#{suffix}"),
      root: Path.join(dir, "artifacts"),
      quota: Module.concat(__MODULE__, "Quota#{suffix}"),
      registry: Module.concat(__MODULE__, "Registry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "Stores#{suffix}"),
      synchronous: :off
    ]

    start_supervised!({ArtifactSupervisor, opts})
    {:ok, runtime} = ArtifactSupervisor.runtime(opts)
    {:ok, store} = ArtifactStores.ensure_record("ignored-search", runtime)
    store
  end
end
