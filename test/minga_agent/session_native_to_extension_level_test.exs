defmodule MingaAgent.SessionNativeToExtensionLevelTest do
  @moduledoc "Switching from a native model to an extension model with levels lands on a level that model has (#5453)."

  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.Test.LevelProvider

  test "a native model on its default level switches to the extension model's default", context do
    registry = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")
    start_supervised!({ProviderRegistry, name: registry, events: nil})
    :ok = MingaAgent.ProviderPacks.Native.register(registry)

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(registry,
        id: "levels_ext",
        source: :config,
        module: LevelProvider,
        display_name: "Levels"
      )

    :ok = ProviderRegistry.report_status(registry, reporter, {:ready, "signed in"})

    :ok =
      ProviderRegistry.report_models(registry, reporter, [
        %{
          id: "neon",
          name: "Gemini 4 Neon",
          thinking_levels: ["low", "high"],
          default_thinking_level: "high"
        }
      ])

    session = start_session(context, session_opts: [provider_registry: registry])
    assert "default" in Session.model_selection(session).policy.reasoning.options
    assert :ok = Session.set_thinking_level(session, "default")
    assert Session.model_selection(session).policy.reasoning.effort == "default"

    assert :ok = Session.set_provider(session, "levels_ext", model: "neon")

    snapshot = Call.state(session).connection.published
    assert snapshot.provider_thinking_level == "high"
    assert %{level: "high"} = Call.state(Session.get_provider(session))
  end
end
