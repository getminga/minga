defmodule MingaAgent.Tools.SandboxDenialTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy

  setup do
    dir = Minga.Test.TempDir.create!()
    {:ok, policy} = SandboxPolicy.for_workspace(dir)
    %{policy: policy, dir: dir}
  end

  describe "classify/3" do
    test "a successful command is never a denial", %{policy: policy} do
      assert SandboxDenial.classify(policy, 0, "Read-only file system") == nil
    end

    test "an ordinary failure is not reported as a denial", %{policy: policy} do
      assert SandboxDenial.classify(policy, 2, "mix: task not found\n") == nil
      assert SandboxDenial.classify(policy, 1, "grep: nothing matched\n") == nil
    end

    test "a read-only file system error is a filesystem denial with its evidence", %{
      policy: policy
    } do
      assert %SandboxDenial{kind: :filesystem, evidence: "Read-only file system", exit_code: 1} =
               SandboxDenial.classify(policy, 1, "sh: /usr/x: Read-only file system")
    end

    test "network failures are denials only while network is off", %{policy: policy} do
      output = "curl: (6) Could not resolve host: example.com"

      assert %SandboxDenial{kind: :network} = SandboxDenial.classify(policy, 6, output)
      assert SandboxDenial.classify(%{policy | allow_network: true}, 6, output) == nil
    end

    test "a missing path under deny_read that exists on the host was hidden by the sandbox", %{
      policy: policy
    } do
      outside = Minga.Test.TempDir.create!()
      File.write!(Path.join(outside, "new.txt"), "x")
      policy = %{policy | deny_read: [SandboxPolicy.canonical_path(outside)]}
      output = "sh: #{Path.join(outside, "new.txt")}: No such file or directory"

      assert %SandboxDenial{kind: :filesystem, evidence: evidence} =
               SandboxDenial.classify(policy, 1, output)

      assert evidence =~ "not visible inside the sandbox"
    end

    test "allow_read re-opens a path inside a denied region, so a miss there is ordinary", %{
      policy: policy
    } do
      outside = SandboxPolicy.canonical_path(Minga.Test.TempDir.create!())
      File.write!(Path.join(outside, "new.txt"), "x")
      policy = %{policy | deny_read: [outside], allow_read: [Path.join(outside, "new.txt")]}
      output = "sh: #{Path.join(outside, "new.txt")}: No such file or directory"

      assert SandboxDenial.classify(policy, 1, output) == nil
    end

    test "a missing path whose directory does not exist on the host is an ordinary mistake", %{
      policy: policy
    } do
      output = "cat: /definitely/not/here/file: No such file or directory"

      assert SandboxDenial.classify(policy, 1, output) == nil
    end

    test "a missing file in the workspace is an ordinary mistake", %{policy: policy, dir: dir} do
      output = "cat: #{Path.join(dir, "nope.txt")}: No such file or directory"

      assert SandboxDenial.classify(policy, 1, output) == nil
    end
  end

  describe "backend_failure?/2" do
    test "recognizes the backend's own startup error" do
      assert SandboxDenial.backend_failure?(1, "bwrap: No permissions to create new namespace")

      assert SandboxDenial.backend_failure?(
               71,
               "sandbox-exec: sandbox_apply: Operation not permitted"
             )
    end

    test "does not treat a command's own output or a success as a backend failure" do
      refute SandboxDenial.backend_failure?(1, "make: *** error")
      refute SandboxDenial.backend_failure?(0, "bwrap: printed by the command itself")
    end
  end

  describe "notice/1" do
    test "says nothing was rolled back" do
      denial = %SandboxDenial{kind: :filesystem, evidence: "Read-only file system", exit_code: 1}

      assert SandboxDenial.notice(denial) =~ "nothing was rolled back"
    end
  end
end
