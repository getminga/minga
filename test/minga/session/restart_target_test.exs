defmodule Minga.Session.RestartTargetTest do
  use ExUnit.Case, async: true

  alias Minga.Session.RestartTarget

  @moduletag :tmp_dir

  test "writes and consumes a project root strictly once per instance", %{tmp_dir: root} do
    session_dir = Path.join(root, "sessions")
    project_dir = Path.join(root, "project")
    File.mkdir_p!(project_dir)

    opts = [session_dir: session_dir, instance_id: "inst-a"]
    other_opts = [session_dir: session_dir, instance_id: "inst-b"]

    assert :none = RestartTarget.take(opts)
    assert :ok = RestartTarget.write(project_dir, opts)
    assert :none = RestartTarget.take(other_opts)
    assert {:ok, ^project_dir} = RestartTarget.take(opts)
    assert :none = RestartTarget.take(opts)
  end

  test "writes and consumes nil when restarting from projectless Home", %{tmp_dir: root} do
    session_dir = Path.join(root, "sessions")
    opts = [session_dir: session_dir, instance_id: "inst-home"]

    assert :ok = RestartTarget.write(nil, opts)
    assert {:ok, nil} = RestartTarget.take(opts)
    assert :none = RestartTarget.take(opts)
  end

  test "deletes malformed or missing-directory targets and returns :none", %{tmp_dir: root} do
    session_dir = Path.join(root, "sessions")
    opts = [session_dir: session_dir, instance_id: "inst-bad"]
    target = RestartTarget.path(opts)
    File.mkdir_p!(session_dir)

    File.write!(target, "{not json")
    assert :none = RestartTarget.take(opts)
    refute File.exists?(target)

    gone_dir = Path.join(root, "deleted-project")
    assert :ok = RestartTarget.write(gone_dir, opts)
    assert :none = RestartTarget.take(opts)
    refute File.exists?(target)
  end

  test "writes target file with mode 0600 and sanitizes instance IDs", %{tmp_dir: root} do
    session_dir = Path.join(root, "sessions")
    opts = [session_dir: session_dir, instance_id: "a/b:c"]
    path = RestartTarget.path(opts)

    assert Path.basename(path) == "restart-a_b_c.json"
    assert :ok = RestartTarget.write(nil, opts)
    assert {:ok, %File.Stat{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end
end
