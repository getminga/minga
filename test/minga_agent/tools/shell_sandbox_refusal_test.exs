defmodule MingaAgent.Tools.ShellSandboxRefusalTest do
  # Starts OS processes (or proves none started).
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.ProcessBackend.System, as: SystemBackend
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  @moduletag :heavy

  setup do
    Minga.Test.SandboxEnabled.use!()
  end

  setup do
    dir = Minga.Test.TempDir.create!()
    %{dir: dir, marker: Path.join(dir, "ran")}
  end

  test "a command with no sandbox policy is refused and never started", %{
    dir: dir,
    marker: marker
  } do
    assert {:error, message} = Shell.execute("touch #{marker}", dir, 5)

    assert message =~ "Command not run"
    assert message =~ "does not run agent commands without one"
    refute File.exists?(marker)
  end

  test "an unavailable backend refuses the command instead of running it unconfined", %{
    dir: dir,
    marker: marker
  } do
    {:ok, policy} = SandboxPolicy.for_workspace(dir)

    assert {:error, message} =
             Shell.execute("touch #{marker}", dir, 5, sandbox: policy, sandbox_backend: String)

    assert message =~ "Command not run"
    refute File.exists?(marker)
  end

  test "the production process backend confines a shell command by default", %{dir: dir} do
    assert {:ok, output} = SystemBackend.shell("echo \"$PAGER\"", dir, 5, [])

    assert output == "cat"
  end

  test "the production process backend refuses a working directory that does not exist", %{
    dir: dir,
    marker: marker
  } do
    missing = Path.join(dir, "missing")

    assert {:error, message} = SystemBackend.shell("touch #{marker}", missing, 5, [])

    assert message =~ "Command not run"
    refute File.exists?(marker)
  end
end
