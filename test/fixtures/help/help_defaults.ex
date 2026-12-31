defmodule Minga.Test.HelpDefaultsFixture do
  @moduledoc "A fixture outside the published module list."

  @typedoc "A step identifier."
  @type step :: atom()

  @doc "Receives the current step."
  @callback resume(step()) :: :ok

  @doc "Runs a step or returns the provided fallback."
  @spec step(Macro.t(), Macro.t()) :: Macro.t()
  defmacro step(value, fallback \\ nil) do
    quote do: unquote(value) || unquote(fallback)
  end

  @doc "Returns a short name."
  @deprecated "Use the identifier instead."
  @spec short_name() :: String.t()
  def short_name, do: "step"

  @spec undocumented() :: :ok
  def undocumented, do: :ok

  @doc false
  @spec discovery_helper(term()) :: :ok
  def discovery_helper(_argument \\ nil), do: :ok
end
