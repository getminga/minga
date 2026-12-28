defmodule Minga.Test.HelpDefaultsFixture do
  @moduledoc false

  @doc "Runs the step."
  @doc minga_help: :config
  @spec step(Macro.t(), Macro.t()) :: Macro.t()
  defmacro step(value, fallback \\ nil) do
    quote do: unquote(value) || unquote(fallback)
  end

  @doc false
  @spec discovery_helper(term()) :: :ok
  def discovery_helper(_argument \\ nil), do: :ok
end

defmodule Minga.Test.HelpUnclassifiedFunctionFixture do
  @moduledoc false

  @doc false
  @spec new_function() :: :ok
  def new_function(), do: :ok
end

defmodule Minga.Test.HelpUnclassifiedMacroFixture do
  @moduledoc false

  @doc "Invoked from the DSL."
  @spec new_macro(Macro.t()) :: Macro.t()
  defmacro new_macro(name), do: name
end

defmodule Minga.Test.HelpMissingDocsFixture do
  @moduledoc false

  @doc false
  @doc minga_help: :config
  @spec undocumented() :: :ok
  def undocumented(), do: :ok
end
