defmodule Minga.Test.FailingSandboxBackend do
  @moduledoc "Test sandbox backend that is available but cannot wrap a command."

  @behaviour MingaAgent.Tools.SandboxBackend

  @impl true
  @spec available?() :: true
  def available?, do: true

  @impl true
  @spec wrap_argv(MingaAgent.Tools.SandboxPolicy.t(), [String.t(), ...]) ::
          {:error, :simulated_backend_failure}
  def wrap_argv(_policy, _argv), do: {:error, :simulated_backend_failure}
end
