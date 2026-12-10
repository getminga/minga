defmodule Minga.Extension.ProvidersTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.InvocationContext
  alias Minga.Extension.Providers
  alias MingaAgent.Provider.Reporter
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Providers.Native

  setup do
    registry = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")

    start_supervised!(%{
      id: registry,
      start: {ProviderRegistry, :start_link, [[name: registry]]}
    })

    {:ok, registry: registry}
  end

  test "rejects registration outside an extension context", %{registry: registry} do
    assert {:error, :no_extension_context} =
             Providers.register(
               [id: "acp", module: Native, display_name: "ACP"],
               registry: registry
             )
  end

  test "registers a provider under the active extension source and reports status", %{
    registry: registry
  } do
    result =
      InvocationContext.with_source({:extension, :agy_acp}, fn ->
        Providers.register(
          [id: "agy_acp", module: Native, display_name: "Antigravity (ACP)"],
          registry: registry
        )
      end)

    assert {:ok, %Reporter{provider_id: "agy_acp"} = reporter} = result
    assert {:ok, entry} = ProviderRegistry.lookup(registry, "agy_acp")
    assert entry.spec.source == {:extension, :agy_acp}
    assert entry.spec.display_name == "Antigravity (ACP)"

    assert :ok =
             Providers.report_status(reporter, {:ready, "user@example.com"}, registry: registry)

    assert :ok =
             Providers.report_models(
               reporter,
               [%{id: "claude-sonnet-4", name: "Claude Sonnet 4", description: "Fast"}],
               registry: registry
             )

    assert {:ok, updated} = ProviderRegistry.lookup(registry, "agy_acp")
    assert updated.status.availability == {:ready, "user@example.com"}

    assert updated.models == [
             %{
               id: "claude-sonnet-4",
               name: "Claude Sonnet 4",
               description: "Fast",
               thinking_levels: [],
               default_thinking_level: nil
             }
           ]

    assert :ok = ProviderRegistry.unregister_source(registry, {:extension, :agy_acp})
    assert {:error, :not_found} = ProviderRegistry.lookup(registry, "agy_acp")
  end
end
