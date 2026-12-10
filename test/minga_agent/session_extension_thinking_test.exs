defmodule MingaAgent.SessionExtensionThinkingTest do
  @moduledoc """
  An extension model that reports thinking levels shows once, with its level in the thinking control (#5453).
  """

  use ExUnit.Case, async: true

  alias Minga.Test.Call
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaEditor.Agent.UIState

  defmodule LevelProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider
    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(_pid, _request), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl MingaAgent.Provider
    def set_model(pid, model), do: Call.call(pid, {:record, {:set_model, model}})

    @impl MingaAgent.Provider
    def set_thinking_level(pid, level),
      do: Call.call(pid, {:record, {:set_thinking_level, level}})

    @impl GenServer
    def init(opts),
      do:
        {:ok,
         %{model: Keyword.get(opts, :model), level: Keyword.get(opts, :thinking_level), calls: []}}

    @impl GenServer
    def handle_call({:record, call}, _from, state),
      do: {:reply, :ok, %{state | calls: state.calls ++ [call]}}
  end

  setup_all do
    _providers = LLMDB.providers()
    :ok
  end

  setup do
    events = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    registry = Module.concat(__MODULE__, "Registry#{System.unique_integer([:positive])}")

    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({ProviderRegistry, name: registry, events: events})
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
        %{id: "carbon", name: "Gemini 4 Carbon", thinking_levels: ["high", "low", "medium"]},
        %{
          id: "neon",
          name: "Gemini 4 Neon",
          thinking_levels: ["low", "xhigh"],
          default_thinking_level: "xhigh"
        },
        %{id: "orchestrator", name: "Orchestrator (Neon)"}
      ])

    {:ok, session} =
      start_supervised(
        {Session,
         id: "levels-#{System.unique_integer([:positive])}",
         provider_registry: registry,
         events_registry: events,
         persist?: false,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end}
      )

    %{session: session}
  end

  test "a model with levels starts on its default and shows name and level apart", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")

    provider = provider_pid(session)
    assert %{model: "carbon", level: "medium", calls: []} = Call.state(provider)

    snapshot = published(session)
    assert snapshot.provider_model_name == "carbon"
    assert snapshot.provider_model_label == "Gemini 4 Carbon"
    assert snapshot.provider_thinking_levels == ["low", "medium", "high"]
    assert snapshot.provider_thinking_level == "medium"

    panel = UIState.new() |> UIState.project_connection(snapshot) |> Map.fetch!(:panel)
    assert panel.model_name == "Gemini 4 Carbon"
    assert panel.thinking_level == "medium"
    assert panel.thinking_options == ["low", "medium", "high"]
  end

  test "a level the model offers is sent to the provider, and one it lacks is refused", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    provider = provider_pid(session)

    assert :ok = Session.set_thinking_level(session, "high")
    assert published(session).provider_thinking_level == "high"

    assert {:error, message} = Session.set_thinking_level(session, "xhigh")
    assert message =~ "Gemini 4 Carbon offers thinking low, medium, high"

    assert {:ok, %{"level" => "low"}} = Session.cycle_thinking_level(session)
    assert published(session).provider_thinking_level == "low"

    assert %{calls: [{:set_thinking_level, "high"}, {:set_thinking_level, "low"}]} =
             Call.state(provider)
  end

  test "switching model keeps the level when offered, else the nearest, then sends it", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    provider = provider_pid(session)
    assert :ok = Session.set_thinking_level(session, "high")

    assert :ok = Session.set_model(session, "neon")
    snapshot = published(session)
    assert snapshot.provider_model_label == "Gemini 4 Neon"
    assert snapshot.provider_thinking_level == "xhigh"

    assert %{calls: [_high, {:set_model, "neon"}, {:set_thinking_level, "xhigh"}]} =
             Call.state(provider)
  end

  test "a model with no levels shows no level and offers none", %{session: session} do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    assert :ok = Session.set_model(session, "orchestrator")

    snapshot = published(session)
    assert snapshot.provider_model_label == "Orchestrator (Neon)"
    assert snapshot.provider_thinking_level == nil
    assert ConnectionSnapshot.provider_thinking_options(snapshot) == []

    panel = UIState.new() |> UIState.project_connection(snapshot) |> Map.fetch!(:panel)
    assert panel.thinking_level == nil
    assert panel.thinking_options == []
  end

  test "a provider that reports no levels keeps the levels it always had", %{session: session} do
    assert :ok = Session.set_provider(session, "levels_ext", model: "unlisted")

    snapshot = published(session)
    assert snapshot.provider_model_label == nil
    assert ConnectionSnapshot.provider_thinking_options(snapshot) == ~w(off low medium high)

    # The provider interprets the level itself, as before.
    assert :ok = Session.set_thinking_level(session, "high")
    assert %{calls: [{:set_thinking_level, "high"}]} = Call.state(provider_pid(session))
  end

  defp published(session), do: Call.state(session).connection.published

  defp provider_pid(session),
    do: session |> Call.state() |> Map.fetch!(:provider) |> ProviderLifecycle.pid()
end
