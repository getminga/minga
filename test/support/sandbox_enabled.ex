defmodule Minga.Test.SandboxEnabled do
  @moduledoc """
  Turns the agent command sandbox on for a test that depends on it.

  `test_helper.exs` turns it on for the whole suite, but any suite that calls `Minga.Config.Options.reset/0` puts it back to its default, off. Which tests see that depends on the order and partition they run in, so a suite whose assertions need the sandbox calls `use!/0` in its setup. It sets the suite's own value, so there is nothing to restore. The caller must not be async.
  """

  @spec use!() :: :ok
  def use! do
    {:ok, true} = Minga.Config.Options.set(:agent_sandbox_enabled, true)
    :ok
  end
end
