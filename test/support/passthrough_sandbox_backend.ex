defmodule Minga.Test.PassthroughSandboxBackend do
  @moduledoc """
  Test-only sandbox backend that applies the policy's environment and runs the command unconfined.

  Suites that exercise shell transport, retention, job ownership or approval flow need real commands but not real confinement, and CI hosts may not allow unprivileged namespaces. `config/test.exs` selects this module through `config :minga, sandbox_test_backend:`, which `MingaAgent.Tools.SandboxBackend.Resolver` reads at compile time, so it cannot be enabled in a release. It lives under `test/support`, which is not compiled into releases.

  A suite that tests the fallback calls `simulate_unavailable/0` or `simulate_wrap_error/0` and `reset/0` afterwards. Both simulate a property of the whole host, so such a suite must not be async.

  Enforcement tests never use it: they name the real backend with `backend: Bubblewrap` or `backend: SandboxExec`.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxPolicy

  # The check on global state in tests is wrong for these three: whether the host can confine a command is VM-wide in production too (`Availability` caches it in `:persistent_term`), and the Session and the command tools take no backend that a test could pass in.
  @doc "Makes the backend report that it cannot confine commands, until `reset/0`."
  @spec simulate_unavailable() :: :ok
  def simulate_unavailable do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :sandbox_test_backend_available, false)
  end

  @doc "Makes `wrap_argv/2` fail, until `reset/0`."
  @spec simulate_wrap_error() :: :ok
  def simulate_wrap_error do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :sandbox_test_backend_wrap_error, true)
  end

  @doc "Undoes both simulations."
  @spec reset() :: :ok
  def reset do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :sandbox_test_backend_available)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :sandbox_test_backend_wrap_error)
  end

  @impl true
  @spec available?() :: boolean()
  def available?, do: Application.get_env(:minga, :sandbox_test_backend_available, true)

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{env: env}, [_ | _] = argv) do
    if Application.get_env(:minga, :sandbox_test_backend_wrap_error, false) do
      {:error, :simulated_backend_failure}
    else
      assignments = Enum.map(env, fn {name, value} -> name <> "=" <> value end)
      {:ok, ["/usr/bin/env" | assignments] ++ argv}
    end
  end
end
