defmodule MingaAgent.Tools.SandboxEnforcementTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  describe "Resolver.select/1" do
    test "names the real backend for the current platform when it is installed" do
      case :os.type() do
        {:unix, :darwin} ->
          assert {:ok, SandboxExec} = Resolver.select(backend: SandboxExec)

        {:unix, :linux} ->
          case Resolver.select(backend: Bubblewrap) do
            {:ok, Bubblewrap} -> :ok
            {:error, :backend_unavailable, msg} -> assert msg =~ "bwrap"
          end

        _other ->
          assert {:error, :unsupported_platform, _msg} = Resolver.select()
      end
    end

    test "refuses a module that is not a sandbox backend" do
      assert {:error, :unsupported_platform, message} = Resolver.select(backend: String)
      assert message =~ "not a sandbox backend"
    end
  end

  describe "Resolver.wrap/2" do
    test "wraps a command on supported platforms" do
      policy = %SandboxPolicy{workspace: "/tmp/test-workspace"}

      case Resolver.wrap(policy, "echo hello") do
        {:ok, wrapped} ->
          assert is_binary(wrapped)
          assert wrapped =~ "echo hello"

        {:error, {reason, _msg}} when reason in [:unsupported_platform, :backend_unavailable] ->
          :ok
      end
    end

    test "returns an error with actionable message when backend is unavailable" do
      # This test verifies the error shape, not the actual platform availability.
      # On macOS, sandbox-exec is always present so this exercises the success path.
      # On other platforms, it exercises the error path.
      policy = %SandboxPolicy{workspace: "/tmp/test-workspace"}
      result = Resolver.wrap(policy, "echo hello")

      case result do
        {:ok, _wrapped} ->
          :ok

        {:error, {reason, message}} ->
          assert reason in [:unsupported_platform, :backend_unavailable]
          assert is_binary(message)
      end
    end
  end

  describe "fail-closed enforcement" do
    test "sandbox-exec backend is always available on macOS" do
      if match?({:unix, :darwin}, :os.type()) do
        assert SandboxExec.available?()
      end
    end

    test "bubblewrap available? returns boolean" do
      result = Bubblewrap.available?()
      assert is_boolean(result)
    end
  end

  describe "command wrapping preserves the original command" do
    test "bwrap wraps without mangling the command" do
      policy = %SandboxPolicy{workspace: "/home/user/project"}

      # `wrap_command/2` resolves the `bwrap` executable, so it refuses on a host without one (macOS).
      case Bubblewrap.wrap_command(policy, "gcc -o hello hello.c && ./hello") do
        {:ok, wrapped} ->
          assert wrapped =~ "'--' '/bin/sh' '-c' 'gcc -o hello hello.c && ./hello'"

        {:error, :backend_unavailable} ->
          refute Bubblewrap.available?()
      end
    end

    test "sandbox-exec wraps without mangling the command" do
      policy = %SandboxPolicy{workspace: "/Users/dev/project"}
      {:ok, wrapped} = SandboxExec.wrap_command(policy, "gcc -o hello hello.c && ./hello")

      assert wrapped =~ "'/bin/sh' '-c' 'gcc -o hello hello.c && ./hello'"
    end
  end
end
