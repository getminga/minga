defmodule Minga.Test.UnavailableSandboxBackend do
  @moduledoc "Test sandbox backend that cannot be selected on this host."

  @behaviour MingaAgent.Tools.SandboxBackend

  @impl true
  @spec available?() :: false
  def available?, do: false

  @impl true
  @spec wrap_argv(MingaAgent.Tools.SandboxPolicy.t(), [String.t(), ...]) :: {:error, :unavailable}
  def wrap_argv(_policy, _argv), do: {:error, :unavailable}
end
