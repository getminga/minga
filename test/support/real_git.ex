defmodule Minga.Test.RealGit do
  @moduledoc """
  Points `Minga.Git` at the real Git backend for one test, and restores the configured one afterwards.

  The suite stubs Git. `Minga.Git` reads its backend from application env and the tools take no backend argument, so a test that needs real repositories has to set it globally and must not be async.
  """

  @doc "Selects `Minga.Git.System` until the calling test exits."
  @spec use!() :: :ok
  def use! do
    previous = Application.fetch_env(:minga, :git_module)

    # The check is wrong here: the backend is global by design and there is nothing to inject it into.
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :git_module, Minga.Git.System)
    ExUnit.Callbacks.on_exit(fn -> restore(previous) end)
  end

  @spec restore({:ok, module()} | :error) :: :ok
  defp restore({:ok, module}) do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :git_module, module)
  end

  defp restore(:error) do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :git_module)
  end
end
