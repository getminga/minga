defmodule Minga.Test.PassthroughSandboxBackend do
  @moduledoc """
  Test-only sandbox backend that applies the policy's environment and runs the command unconfined.

  Suites that exercise shell transport, retention, job ownership or approval flow need real commands but not real confinement, and CI hosts may not allow unprivileged namespaces. `config/test.exs` puts this module first in `:sandbox_test_backends`. The resolver reads that list at compile time, and this module is not compiled into releases.

  Enforcement tests never use it: they name the real backend with `backend: Bubblewrap` or `backend: SandboxExec`.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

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
end
