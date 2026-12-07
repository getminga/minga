defmodule Minga.Test.ShellHarness do
  @moduledoc """
  Calls `MingaAgent.Tools.Shell` with the default sandbox policy for the working directory.

  `Shell` refuses to run without a policy, so transport tests that care about output collection, timeouts and retention (not confinement) use this wrapper instead of building a policy in every call. Under test the policy is applied by the passthrough backend (see `Minga.Test.PassthroughSandboxBackend`). Enforcement tests call `Shell` directly with `sandbox_backend:` naming the real backend.
  """

  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  @doc "Runs `Shell.execute/4` under the default policy for `cwd`."
  @spec execute(String.t(), String.t(), pos_integer(), keyword()) :: Shell.result()
  def execute(command, cwd, timeout_secs, opts \\ []) do
    Shell.execute(command, cwd, timeout_secs, with_policy(cwd, opts))
  end

  @doc "Runs `Shell.capture/4` under the default policy for `cwd`."
  @spec capture(String.t(), String.t(), pos_integer(), keyword()) :: Shell.result()
  def capture(command, cwd, timeout_secs, opts) do
    Shell.capture(command, cwd, timeout_secs, with_policy(cwd, opts))
  end

  @spec with_policy(String.t(), keyword()) :: keyword()
  defp with_policy(cwd, opts) do
    # A missing directory still gets a policy, so tests of spawn failure reach the spawn.
    policy =
      case SandboxPolicy.for_workspace(cwd) do
        {:ok, policy} -> policy
        {:error, {:invalid_workspace, _path}} -> %SandboxPolicy{workspace: cwd}
      end

    Keyword.put_new(opts, :sandbox, policy)
  end
end
