defmodule MingaAgent.Providers.NativeHookRegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias MingaAgent.Config
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Registry
  alias MingaAgent.Providers.Native
  alias MingaAgent.Test.ModelSelectionFixture

  @tag :tmp_dir
  test "each provider merges only its selected registry with its resolved or explicit config", %{
    tmp_dir: root
  } do
    events = :"native_hook_options_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    options = start_supervised!({Options, name: nil, events_registry: events})

    assert {:ok, _} =
             Options.set(options, :agent_hooks, [
               %{event: :pre_tool_use, tool: "read_file", command: "option hook"}
             ])

    first_registry = registry_with_hook("first registry hook")
    second_registry = registry_with_hook("second registry hook")

    common = [
      subscriber: self(),
      project_root: root,
      skip_api_key_env: true,
      provider: :test,
      model: "test",
      model_selection: ModelSelectionFixture.selection(),
      tools: [],
      options_server: options
    ]

    resolved =
      start_supervised!({Native, [hook_registry: first_registry] ++ common}, id: :resolved)

    config = %Config{
      agent_hooks: [
        %Hook{event: :pre_tool_use, tool_pattern: "read_file", command: "explicit hook"}
      ]
    }

    explicit =
      start_supervised!({Native, [config: config, hook_registry: second_registry] ++ common},
        id: :explicit
      )

    assert Enum.map(Native.agent_hooks(resolved), & &1.command) == [
             "option hook",
             "first registry hook"
           ]

    assert Enum.map(Native.agent_hooks(explicit), & &1.command) == [
             "explicit hook",
             "second registry hook"
           ]
  end

  defp registry_with_hook(command) do
    registry = start_supervised!({Registry, name: nil}, id: make_ref())

    :ok =
      Registry.register_many(:config, [{:pre_tool_use, [tool: "read_file", command: command]}],
        server: registry
      )

    registry
  end
end
