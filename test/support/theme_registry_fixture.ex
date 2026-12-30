defmodule Minga.Test.ThemeRegistryFixture do
  @moduledoc false

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias Minga.Config.ThemeRegistry

  @doc "Starts a private registry whose theme names belong to the test."
  @spec start!([atom()]) :: ThemeRegistry.registry()
  def start!(names) do
    name = :"test_themes_#{System.unique_integer([:positive])}"
    registry = ThemeRegistry.new(name, fn _family, _remove -> :ok end)
    start_supervised!({ThemeRegistry, registry: registry}, id: name)
    themes = Map.new(names, &{&1, :fixture})
    :ok = ThemeRegistry.register_themes(themes, :config, registry)
    registry
  end
end
