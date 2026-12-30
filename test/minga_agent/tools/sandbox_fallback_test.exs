defmodule MingaAgent.Tools.SandboxFallbackTest do
  # Starts OS processes for command capture and backend availability probes.
  use ExUnit.Case, async: false

  alias Minga.Config.Options
  alias Minga.Test.FailingSandboxBackend
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.SandboxProbe
  alias Minga.Test.UnavailableSandboxBackend
  alias MingaAgent.Tools.SandboxBackend.Availability
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  @available_opts [enabled: true, backend: PassthroughSandboxBackend, fail_if_unavailable: false]
  @fallback_opts [enabled: true, backend: UnavailableSandboxBackend, fail_if_unavailable: false]
  @refusal_opts Keyword.put(@fallback_opts, :fail_if_unavailable, true)
  @disabled_opts Keyword.put(@fallback_opts, :enabled, false)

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

  setup do
    workspace = Minga.Test.TempDir.create!() |> SandboxPolicy.canonical_path()

    settings = %{
      deny_read: [],
      allow_read: [],
      allow_write: [],
      deny_write: [],
      allow_mach_lookup: [],
      excluded_commands: [],
      credential_env_vars: []
    }

    {:ok, policy} =
      SandboxPolicy.for_workspace(workspace, settings: settings, env: [{"FALLBACK_MARK", "yes"}])

    %{workspace: workspace, policy: %{policy | scratch_paths: [Path.join(workspace, "scratch")]}}
  end

  describe "Availability" do
    test "a backend whose binary exists but cannot confine a command is unavailable" do
      assert {:unavailable, detail} = Availability.probe(UnusableBackend)
      assert detail =~ "exited 71"
      assert detail =~ "denied by host"
    end

    test "a missing backend is unavailable without running anything" do
      assert {:unavailable, detail} = Availability.probe(UnavailableSandboxBackend)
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
        opts = Keyword.put(@available_opts, :fail_if_unavailable, fail_if?)
        assert Resolver.unavailable_reason(opts) == nil

        assert {:ok, ["/usr/bin/env", "FALLBACK_MARK=yes" | _]} =
                 Resolver.wrap_argv(policy, ["/bin/true"], opts)
      end

      # The test backend adds no "-i"; the fallback does. This is how the two paths differ.
      assert {:ok, argv} = Resolver.wrap_argv(policy, ["/bin/true"], @available_opts)
      refute "-i" in argv
    end

    test "a backend error on one command is that command not running, not a fallback", %{
      policy: policy
    } do
      for fail_if? <- [false, true] do
        assert {:error, {:backend_unavailable, message}} =
                 Resolver.wrap_argv(policy, ["/bin/true"],
                   enabled: true,
                   backend: FailingSandboxBackend,
                   fail_if_unavailable: fail_if?
                 )

        assert message =~ "could not build a sandbox"
        assert Resolver.refusal_message({:backend_unavailable, message}) =~ "Command not run:"
      end
    end

    test "naming a module that is not a backend is an error, not a fallback", %{policy: policy} do
      assert {:error, {:not_a_backend, _}} =
               Resolver.wrap_argv(policy, ["/bin/true"], enabled: true, backend: String)
    end
  end

  describe "Resolver when the sandbox is unavailable" do
    test "reports why, and by default wraps the command for unconfined execution", %{
      policy: policy
    } do
      assert reason = Resolver.unavailable_reason(@fallback_opts)
      assert reason =~ "cannot confine commands"

      assert {:ok, ["/usr/bin/env", "-i" | rest]} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], @fallback_opts)

      assert "FALLBACK_MARK=yes" in rest
      assert Enum.take(rest, -2) == ["/bin/echo", "hi"]
      refute Enum.any?(rest, &String.contains?(&1, "bwrap"))
    end

    test "the fallback creates the temporary directory TMPDIR points at", %{policy: policy} do
      [scratch] = policy.scratch_paths

      assert {:ok, _argv} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], @fallback_opts)

      assert File.dir?(scratch)
      assert {:ok, %File.Stat{mode: mode}} = File.stat(scratch)
      assert Bitwise.band(mode, 0o777) == 0o700
    end

    test "a temporary directory somebody else could write is refused, not used", %{policy: policy} do
      [scratch] = policy.scratch_paths
      File.mkdir_p!(scratch)
      File.chmod!(scratch, 0o777)

      assert {:error, {:unsafe_temp_dir, message}} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], @fallback_opts)

      assert message =~ "cannot be used"
    end

    test "the unconfined environment is the one the sandbox would build, credential-looking names excluded",
         %{policy: policy} do
      {:ok, argv} = Resolver.wrap_argv(policy, ["/usr/bin/env"], @fallback_opts)
      refute Enum.any?(argv, &String.contains?(&1, "still-visible"))
    end

    test "wrap/3 renders the unconfined command as a shell string", %{policy: policy} do
      assert {:ok, wrapped} = Resolver.wrap(policy, "echo hi", @fallback_opts)
      assert wrapped =~ "'/usr/bin/env' '-i'"
      assert wrapped =~ "'/bin/sh' '-c' 'echo hi'"
    end

    test "with :fail_if_unavailable the command is refused with the visible message", %{
      policy: policy
    } do
      assert {:error, {:backend_unavailable, message} = refusal} =
               Resolver.wrap_argv(policy, ["/bin/true"], @refusal_opts)

      assert message =~ "agent_sandbox_fail_if_unavailable"
      assert Resolver.refusal_message(refusal) =~ "Command not run: The sandbox"

      assert {:error, {:backend_unavailable, _}} =
               Resolver.wrap(policy, "true", @refusal_opts)
    end

    test "the option is read from configuration when the caller does not pass it", %{
      policy: policy
    } do
      options_server = start_supervised!({Options, name: nil, events_registry: nil})
      opts = [enabled: true, backend: UnavailableSandboxBackend, options_server: options_server]
      previous = Options.get(options_server, :agent_sandbox_fail_if_unavailable)
      assert previous == false
      assert {:ok, _argv} = Resolver.wrap_argv(policy, ["/bin/true"], opts)

      {:ok, true} = Options.set(options_server, :agent_sandbox_fail_if_unavailable, true)

      assert {:error, {:backend_unavailable, _}} = Resolver.wrap_argv(policy, ["/bin/true"], opts)
    end
  end

  describe "with the sandbox switched off" do
    test "nothing is wrapped and no unavailability is reported, whatever the backend", %{
      policy: policy
    } do
      assert Resolver.unavailable_reason(@disabled_opts) == nil

      assert {:ok, ["/bin/echo", "hi"]} =
               Resolver.wrap_argv(policy, ["/bin/echo", "hi"], @disabled_opts)

      assert {:ok, "echo hi"} = Resolver.wrap(policy, "echo hi", @disabled_opts)
      refute Resolver.confined?(policy, "echo hi", @disabled_opts)
    end

    test "a command runs as it always did: host environment, no sandbox notice", %{
      workspace: workspace
    } do
      assert {:ok, output} =
               Shell.execute("echo $MINGA_TEST_HOST_API_KEY; echo x >&2; exit 1", workspace, 5,
                 sandbox_resolver_opts: @disabled_opts
               )

      assert output =~ "still-visible"

      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5,
                 sandbox_resolver_opts: @disabled_opts
               )

      refute failed =~ "[sandbox:"
    end

    test "a command starts with the pager and terminal settings it always had", %{
      workspace: workspace
    } do
      assert {:ok, output} =
               Shell.execute(~S|echo "$PAGER $GIT_PAGER $TERM"|, workspace, 5,
                 sandbox_resolver_opts: @disabled_opts
               )

      assert String.trim(output) == "cat cat dumb"
    end

    test "a policy passed in changes nothing either", %{workspace: workspace, policy: policy} do
      marker = Path.join(workspace, "ran")

      assert {:ok, _} =
               Shell.execute("touch #{marker}", workspace, 5,
                 sandbox: policy,
                 sandbox_resolver_opts: @disabled_opts
               )

      assert File.exists?(marker)
    end
  end

  describe "Shell without a sandbox" do
    test "runs the command unconfined and adds no sandbox notice", %{
      workspace: workspace,
      policy: policy
    } do
      assert {:ok, output} =
               Shell.execute("echo ran-unconfined; echo $FALLBACK_MARK", workspace, 5,
                 sandbox: policy,
                 sandbox_resolver_opts: @fallback_opts
               )

      assert output =~ "ran-unconfined"
      assert output =~ "yes"

      # A failure that looks like a sandbox denial is an ordinary failure here: nothing was confined.
      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5,
                 sandbox: policy,
                 sandbox_resolver_opts: @fallback_opts
               )

      assert failed =~ "[exit code: 1]"
      refute failed =~ "[sandbox:"
    end

    test "is refused with the visible message when the option is set", %{
      workspace: workspace,
      policy: policy
    } do
      marker = Path.join(workspace, "ran")

      assert {:error, message} =
               Shell.execute("touch #{marker}", workspace, 5,
                 sandbox: policy,
                 sandbox_resolver_opts: @refusal_opts
               )

      assert message =~ "Command not run:"
      refute File.exists?(marker)
    end

    test "an available backend still reports sandbox denials", %{
      workspace: workspace,
      policy: policy
    } do
      assert {:ok, failed} =
               Shell.execute("echo 'Operation not permitted' >&2; exit 1", workspace, 5,
                 sandbox: policy,
                 sandbox_resolver_opts: @available_opts
               )

      assert failed =~ "[sandbox:"
      assert PassthroughSandboxBackend.available?()
    end
  end
end
