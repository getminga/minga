defmodule Minga.Test.PassthroughSandboxBackend do
  @moduledoc """
  Test-only sandbox backend that applies the policy's environment and runs the command unconfined.

  Suites that exercise shell transport, retention, job ownership or approval flow need real commands but not real confinement, and CI hosts may not allow unprivileged namespaces. `config/test.exs` selects this module through `config :minga, sandbox_test_backend:`, which `MingaAgent.Tools.SandboxBackend.Resolver` reads at compile time, so it cannot be enabled in a release. It lives under `test/support`, which is not compiled into releases.

  Enforcement tests never use it: they name the real backend with `backend: Bubblewrap` or `backend: SandboxExec`.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxPolicy

  @impl true
  @spec available?() :: boolean()
  def available?, do: true

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) :: {:ok, [String.t(), ...]}
  def wrap_argv(%SandboxPolicy{env: env}, [_ | _] = argv) do
    assignments = Enum.map(env, fn {name, value} -> name <> "=" <> value end)
    {:ok, ["/usr/bin/env" | assignments] ++ argv}
  end

  @impl true
  @spec wrap_command(SandboxPolicy.t(), String.t()) :: {:ok, String.t()}
  def wrap_command(%SandboxPolicy{} = policy, command) do
    {:ok, argv} = wrap_argv(policy, ["/bin/sh", "-c", command])
    {:ok, SandboxBackend.shell_join(argv)}
  end
end
