defmodule MingaAgent.Hooks.RegistryTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Registry

  @source {:extension, :hook_registry_test}

  setup do
    registry = start_supervised!({Registry, name: nil}, id: make_ref())
    %{registry: registry}
  end

  test "register_many normalizes extension hooks with source metadata", %{registry: registry} do
    assert :ok =
             Registry.register_many(
               @source,
               [
                 {:pre_tool_use, [tool: "write_*", command: "hooks/lint.sh"]},
                 {:session_start, [command: "hooks/start.sh"]}
               ],
               server: registry
             )

    assert [
             %Hook{
               event: :pre_tool_use,
               tool_pattern: "write_*",
               extension_source: :hook_registry_test,
               command: "hooks/lint.sh"
             },
             %Hook{
               event: :session_start,
               extension_source: :hook_registry_test,
               command: "hooks/start.sh"
             }
           ] = Registry.all(registry)
  end

  test "resolving and removing hooks keeps source registrations with their owners", %{
    registry: first_registry
  } do
    second_registry = start_supervised!({Registry, name: nil}, id: make_ref())
    first_options = start_supervised!({Options, name: nil, events_registry: nil}, id: make_ref())
    second_options = start_supervised!({Options, name: nil, events_registry: nil}, id: make_ref())

    assert {:ok, _} = Options.set(first_options, :agent_model, "openai:first")
    assert {:ok, _} = Options.set(second_options, :agent_model, "openai:second")

    assert {:ok, _} =
             Options.set(first_options, :agent_hooks, [
               %{event: :session_start, command: "hooks/first-config.sh"}
             ])

    assert {:ok, _} =
             Options.set(second_options, :agent_hooks, [
               %{event: :session_start, command: "hooks/second-config.sh"}
             ])

    first_hook = {:session_start, [command: "hooks/first-extension.sh"]}

    assert :ok = Registry.register_many(@source, [first_hook, first_hook], server: first_registry)

    assert :ok =
             Registry.register_many(
               @source,
               [{:session_start, [command: "hooks/second-extension.sh"]}],
               server: second_registry
             )

    assert %AgentConfig{
             model: "openai:first",
             selection_intent: %{"model" => "openai:first"},
             agent_hooks: [
               %Hook{command: "hooks/first-config.sh", extension_source: nil},
               %Hook{command: "hooks/first-extension.sh", extension_source: :hook_registry_test}
             ]
           } = AgentConfig.resolve(first_options, first_registry)

    assert %AgentConfig{
             model: "openai:second",
             selection_intent: %{"model" => "openai:second"},
             agent_hooks: [
               %Hook{command: "hooks/second-config.sh", extension_source: nil},
               %Hook{command: "hooks/second-extension.sh", extension_source: :hook_registry_test}
             ]
           } = AgentConfig.resolve(second_options, second_registry)

    assert :ok = Registry.unregister_source(first_registry, @source)

    assert [%Hook{command: "hooks/first-config.sh"}] =
             AgentConfig.agent_hooks(first_options, first_registry)

    assert [
             %Hook{command: "hooks/second-config.sh"},
             %Hook{command: "hooks/second-extension.sh"}
           ] = AgentConfig.agent_hooks(second_options, second_registry)
  end
end
