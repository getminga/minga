defmodule MingaAgent.Tools.SandboxFallbackTest do
  # Flips the test backend's availability through application env and starts OS processes, so it must not run async.
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.SandboxBackend.Availability
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.SandboxProbe

  # A backend whose binary is present but whose confined command fails, like `sandbox-exec` under App Sandbox.
  defmodule UnusableBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.SandboxBackend

    @impl true
    def available?, do: true

    @impl true
    def wrap_argv(_policy, [_ | _]),
      do: {:ok, ["/bin/sh", "-c", "echo denied by host >&2; exit 71"]}
  end

  # Tells the caller each time it is probed: `Availability` builds the argv in the calling process.
  defmodule CountingBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.SandboxBackend

    @impl true
    def available?, do: true

    @impl true
    def wrap_argv(_policy, [_ | _]) do
      send(self(), :probed)
      {:error, :never_ready}
    end
  end

  defmodule MissingBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.SandboxBackend

    @impl true
    def available?, do: false

    @impl true
    def wrap_argv(_policy, [_ | _]), do: {:error, :missing}
  end

  setup do
    Minga.Test.SandboxEnabled.use!()
  end

  setup do
    on_exit(fn ->
      PassthroughSandboxBackend.reset()
      Availability.reset(UnusableBackend)
      Availability.reset(Bubblewrap)
    end)

    workspace = Minga.Test.TempDir.create!()
    {:ok, policy} = SandboxPolicy.for_workspace(workspace, env: [{"FALLBACK_MARK", "yes"}])
    %{workspace: workspace, policy: policy}
  end

  defp unavailable!, do: PassthroughSandboxBackend.simulate_unavailable()

  describe "Availability" do
    test "a backend whose binary exists but cannot confine a command is unavailable" do
      assert {:unavailable, detail} = Availability.probe(UnusableBackend)
      assert detail =~ "exited 71"
      assert detail =~ "denied by host"
    end

    test "a missing backend is unavailable without running anything" do
      assert {:unavailable, detail} = Availability.probe(MissingBackend)
      assert detail =~ "was not found"
    end

    test "the real backend is ready exactly when it can run a confined command" do
      case SandboxProbe.status() do
        :ready ->
          assert Availability.probe(SandboxProbe.backend()) == :ready

        {:unavailable, _reason} ->
          assert {:unavailable, _} = Availability.probe(SandboxProbe.backend())
      end
    end

    test "the result is cached until reset" do
      assert {:unavailable, _} = Availability.status(CountingBackend)
      assert_received :probed

      assert {:unavailable, _} = Availability.status(CountingBackend)
      refute_received :probed

      Availability.reset(CountingBackend)
      assert {:unavailable, _} = Availability.status(CountingBackend)
      assert_received :probed
      Availability.reset(CountingBackend)
    end
  end

  describe "Resolver with an available backend" do
    test "never takes the fallback path, whatever the refusal option says", %{policy: policy} do
      for fail_if? <- [false, true] do
        assert Resolver.unavailable_reason(fail_if_unavailable: fail_if?) == nil

        assert {:ok, ["/usr/bin/env", "FALLBACK_MARK=yes" | _]} =
                 Resolver.wrap_argv(policy, ["/bin/true"], fail_if_unavailable: fail_if?)
      end

      # The test backend adds no "-i"; the fallback does. This is how the two paths differ.
      assert {:ok, argv} = Resolver.wrap_argv(policy, ["/bin/true"], fail_if_unavailable: false)
      refute "-i" in argv
    end

    test "a backend error on one command is that command not running, not a fallback", %{
      policy: policy
    } do
      PassthroughSandboxBackend.simulate_wrap_error()

      for fail_if? <- [false, true] do
        assert {:error, {:backend_unavailable, message}} =
                 Resolver.wrap_argv(policy, ["/bin/true"], fail_if_unavailable: fail_if?)

        assert message =~ "could not build a sandbox"
        assert Resolver.refusal_message({:backend_unavailable, message}) =~ "Command not run:"
      end
    end

    test "naming a module that is not a backend is an error, not a fallback", %{policy: policy} do
      assert {:error, {:not_a_backend, _}} =
               Resolver.wrap_argv(policy, ["/bin/true"], backend: String)
    end
  end

  describe "Resolver when the sandbox is unavailable" do
    setup do
      unavailable!()
      :ok
    end

    test "reports why, and by default wraps the command for unconfined execution", %{
      policy: policy
    } do
      assert reason = Resolver.unavailable_reason()
      assert reason =~ "cannot confine commands"

      assert {:ok, ["/usr/bin/env", "-i" | rest]} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], fail_if_unavailable: false)

      assert "FALLBACK_MARK=yes" in rest
      assert Enum.take(rest, -2) == ["/bin/echo", "hi"]
      refute Enum.any?(rest, &String.contains?(&1, "bwrap"))
    end

    test "the fallback creates the temporary directory TMPDIR points at", %{policy: policy} do
      [scratch] = policy.scratch_paths
      File.rm_rf!(scratch)

      assert {:ok, _argv} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], fail_if_unavailable: false)

      assert File.dir?(scratch)
      assert {:ok, %File.Stat{mode: mode}} = File.stat(scratch)
      assert Bitwise.band(mode, 0o777) == 0o700
    end

    test "a temporary directory somebody else could write is refused, not used", %{policy: policy} do
      [scratch] = policy.scratch_paths
      File.mkdir_p!(scratch)
      File.chmod!(scratch, 0o777)
      on_exit(fn -> File.chmod(scratch, 0o700) end)

      assert {:error, {:unsafe_temp_dir, message}} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], fail_if_unavailable: false)

      assert message =~ "cannot be used"
    end

    test "the unconfined environment is the one the sandbox would build, credential-looking names excluded",
         %{policy: policy} do
      {:ok, argv} = Resolver.wrap_argv(policy, ["/usr/bin/env"], fail_if_unavailable: false)
      refute Enum.any?(argv, &String.contains?(&1, "still-visible"))
    end

    test "wrap/3 renders the unconfined command as a shell string", %{policy: policy} do
      assert {:ok, wrapped} = Resolver.wrap(policy, "echo hi", fail_if_unavailable: false)
      assert wrapped =~ "'/usr/bin/env' '-i'"
      assert wrapped =~ "'/bin/sh' '-c' 'echo hi'"
    end

    test "with :fail_if_unavailable the command is refused with the visible message", %{
      policy: policy
    } do
      assert {:error, {:backend_unavailable, message} = refusal} =
               Resolver.wrap_argv(policy, ["/bin/true"], fail_if_unavailable: true)

      assert message =~ "agent_sandbox_fail_if_unavailable"
      assert Resolver.refusal_message(refusal) =~ "Command not run: The sandbox"

      assert {:error, {:backend_unavailable, _}} =
               Resolver.wrap(policy, "true", fail_if_unavailable: true)
    end

    test "the option is read from configuration when the caller does not pass it", %{
      policy: policy
    } do
      previous = Minga.Config.get(:agent_sandbox_fail_if_unavailable)
      assert previous == false
      assert {:ok, _argv} = Resolver.wrap_argv(policy, ["/bin/true"])

      {:ok, true} = Minga.Config.Options.set(:agent_sandbox_fail_if_unavailable, true)
      on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_fail_if_unavailable, false) end)

      assert {:error, {:backend_unavailable, _}} = Resolver.wrap_argv(policy, ["/bin/true"])
    end
  end

  describe "with the sandbox switched off" do
    setup do
      {:ok, false} = Minga.Config.Options.set(:agent_sandbox_enabled, false)
      on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_enabled, true) end)
      :ok
    end

    test "nothing is wrapped and no unavailability is reported, whatever the backend", %{
      policy: policy
    } do
      unavailable!()

      assert Resolver.unavailable_reason() == nil
      assert {:ok, ["/bin/echo", "hi"]} = Resolver.wrap_argv(policy, ["/bin/echo", "hi"])
      assert {:ok, "echo hi"} = Resolver.wrap(policy, "echo hi")
      refute Resolver.confined?(policy, "echo hi")
    end

    test "a command runs as it always did: host environment, no sandbox notice", %{
      workspace: workspace
    } do
      assert {:ok, output} =
               Shell.execute("echo $MINGA_TEST_HOST_API_KEY; echo x >&2; exit 1", workspace, 5)

      assert output =~ "still-visible"

      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5)

      refute failed =~ "[sandbox:"
    end

    test "a command starts with the pager and terminal settings it always had", %{
      workspace: workspace
    } do
      assert {:ok, output} =
               Shell.execute(~S|echo "$PAGER $GIT_PAGER $TERM"|, workspace, 5)

      assert String.trim(output) == "cat cat dumb"
    end

    test "a policy passed in changes nothing either", %{workspace: workspace, policy: policy} do
      marker = Path.join(workspace, "ran")
      assert {:ok, _} = Shell.execute("touch #{marker}", workspace, 5, sandbox: policy)
      assert File.exists?(marker)
    end
  end

  describe "Shell without a sandbox" do
    test "runs the command unconfined and adds no sandbox notice", %{
      workspace: workspace,
      policy: policy
    } do
      unavailable!()

      assert {:ok, output} =
               Shell.execute("echo ran-unconfined; echo $FALLBACK_MARK", workspace, 5,
                 sandbox: policy
               )

      assert output =~ "ran-unconfined"
      assert output =~ "yes"

      # A failure that looks like a sandbox denial is an ordinary failure here: nothing was confined.
      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5,
                 sandbox: policy
               )

      assert failed =~ "[exit code: 1]"
      refute failed =~ "[sandbox:"
    end

    test "is refused with the visible message when the option is set", %{
      workspace: workspace,
      policy: policy
    } do
      unavailable!()
      {:ok, true} = Minga.Config.Options.set(:agent_sandbox_fail_if_unavailable, true)
      on_exit(fn -> Minga.Config.Options.set(:agent_sandbox_fail_if_unavailable, false) end)
      marker = Path.join(workspace, "ran")

      assert {:error, message} = Shell.execute("touch #{marker}", workspace, 5, sandbox: policy)
      assert message =~ "Command not run:"
      refute File.exists?(marker)
    end

    test "an available backend still reports sandbox denials", %{
      workspace: workspace,
      policy: policy
    } do
      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5,
                 sandbox: policy
               )

      assert failed =~ "[sandbox:"
      assert PassthroughSandboxBackend.available?()
    end
  end
end
