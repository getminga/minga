defmodule Minga.Remote.ServerReleasesTest do
  use ExUnit.Case, async: true

  alias Minga.Remote.ServerReleases

  @moduletag :tmp_dir

  test "prune keeps current and one previous release directory", %{tmp_dir: dir} do
    for {version, mtime} <- [
          {"0.1.0-dev.1", 1_700_000_001},
          {"0.1.0-dev.2", 1_700_000_002},
          {"0.1.0-dev.3", 1_700_000_003},
          {"0.1.0-dev.4", 1_700_000_004}
        ] do
      path = Path.join(dir, version)
      File.mkdir_p!(path)
      File.touch!(path, mtime)
    end

    File.ln_s!("0.1.0-dev.4", Path.join(dir, "current"))

    assert {:ok, pruned} = ServerReleases.prune(dir)
    assert Enum.sort(pruned) == ["0.1.0-dev.1", "0.1.0-dev.2"]
    assert File.dir?(Path.join(dir, "0.1.0-dev.3"))
    assert File.dir?(Path.join(dir, "0.1.0-dev.4"))
  end

  test "prune protects running version in keep_versions even after current flipped", %{
    tmp_dir: dir
  } do
    for {version, mtime} <- [
          {"0.1.0-dev.1", 1_700_000_001},
          {"0.1.0-dev.2", 1_700_000_002},
          {"0.1.0-dev.3", 1_700_000_003}
        ] do
      path = Path.join(dir, version)
      File.mkdir_p!(path)
      File.touch!(path, mtime)
    end

    File.ln_s!("0.1.0-dev.3", Path.join(dir, "current"))

    assert {:ok, ["0.1.0-dev.2"]} =
             ServerReleases.prune(dir, keep_versions: ["0.1.0-dev.1"], keep_previous: 0)

    assert File.dir?(Path.join(dir, "0.1.0-dev.1"))
    assert File.dir?(Path.join(dir, "0.1.0-dev.3"))
  end
end
