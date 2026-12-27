defmodule Minga.Project.WorkspaceSnapshotTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot

  test "known_file?/2 checks normalized inventory membership and clears on invalidate" do
    root = %Root{kind: :directory, path: "/tmp/example"}
    snapshot = WorkspaceSnapshot.activate(root)
    refute WorkspaceSnapshot.known_file?(snapshot, "lib/minga.ex")

    populated =
      WorkspaceSnapshot.complete_rebuild(snapshot, ["./lib/minga.ex", "test/minga_test.exs"])

    assert WorkspaceSnapshot.known_file?(populated, "lib/minga.ex")
    assert WorkspaceSnapshot.known_file?(populated, "./lib/minga.ex")
    assert WorkspaceSnapshot.known_file?(populated, "././test/minga_test.exs")
    refute WorkspaceSnapshot.known_file?(populated, "lib/missing.ex")

    cleared = WorkspaceSnapshot.invalidate(populated)
    refute WorkspaceSnapshot.known_file?(cleared, "lib/minga.ex")
    refute WorkspaceSnapshot.known_file?(nil, "lib/minga.ex")
  end
end
