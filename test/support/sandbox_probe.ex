defmodule Minga.Test.SandboxProbe do
  @moduledoc """
  Reports whether the host can run the real OS sandbox backend, by running a trivial confined command.

  Finding `bwrap` on `PATH` is not enough: containers and hardened hosts often disable unprivileged user namespaces, so the probe starts a real sandbox and checks that the command inside it ran.
  """

  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxPolicy

  @doc "The real backend for this platform, or `nil` when none is selectable."
  @spec backend() :: module() | nil
  def backend do
    case :os.type() do
      {:unix, :darwin} -> MingaAgent.Tools.SandboxBackend.SandboxExec
      {:unix, :linux} -> MingaAgent.Tools.SandboxBackend.Bubblewrap
      _other -> nil
    end
  end

  @doc "`:ready` when a confined command runs, otherwise `{:unavailable, reason}`."
  @spec status() :: :ready | {:unavailable, String.t()}
  def status do
    with backend when not is_nil(backend) <- backend(),
         {:ok, dir} <- scratch_dir(),
         {:ok, policy} <- SandboxPolicy.for_workspace(dir),
         {:ok, argv} <- argv(policy, backend) do
      [exe | args] = argv

      # Run from the scratch workspace, as production does: the test's own directory is outside the policy.
      try do
        case System.cmd(exe, args, stderr_to_stdout: true, cd: dir) do
          {"probe-ok\n", 0} -> :ready
          {output, status} -> {:unavailable, "backend exited #{status}: #{String.trim(output)}"}
        end
      after
        Resolver.release()
        File.rm_rf(dir)
      end
    else
      nil -> {:unavailable, "no sandbox backend for this platform"}
      {:error, reason} -> {:unavailable, inspect(reason)}
    end
  rescue
    error -> {:unavailable, Exception.message(error)}
  end

  @spec argv(SandboxPolicy.t(), module()) :: {:ok, [String.t(), ...]} | {:error, term()}
  defp argv(policy, backend) do
    case Resolver.wrap_argv(policy, ["/bin/sh", "-c", "echo probe-ok"],
           backend: backend,
           enabled: true
         ) do
      {:ok, argv} -> {:ok, argv}
      {:error, {_reason, message}} -> {:error, message}
    end
  end

  @spec scratch_dir() :: {:ok, String.t()}
  defp scratch_dir do
    dir =
      Path.join(System.tmp_dir!(), "minga-sandbox-probe-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    {:ok, dir}
  end
end
