defmodule MingaAgent.Hooks.RegistryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Registry

  @source {:extension, :hook_registry_test}

  setup do
    %{registry: start_supervised!({Registry, name: nil})}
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

    hooks = Registry.all(registry)
    assert [%Hook{}, %Hook{}] = hooks
    assert Enum.map(hooks, & &1.extension_source) == [:hook_registry_test, :hook_registry_test]
    assert Enum.map(hooks, & &1.command) == ["hooks/lint.sh", "hooks/start.sh"]
  end

  test "AgentConfig.resolve includes source-owned registry hooks once", %{registry: registry} do
    assert :ok =
             Registry.register_many(@source, [{:session_start, [command: "hooks/start.sh"]}],
               server: registry
             )

    config =
      AgentConfig.resolve(
        read_option: fn _key, default -> default end,
        find_default_model: fn -> nil end,
        read_extension_hooks: fn -> Registry.all(registry) end
      )

    assert [%Hook{command: "hooks/start.sh", extension_source: :hook_registry_test}] =
             config.agent_hooks
  end
end
