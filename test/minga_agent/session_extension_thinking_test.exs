defmodule MingaAgent.SessionExtensionThinkingTest do
  @moduledoc """
  An extension model that reports thinking levels shows once, with its level in the thinking control (#5453).
  """

  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.AgentChat.SendErrorRecovery
  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.LevelProvider
  alias MingaEditor.Agent.UIState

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

    %{session: session, registry: registry, reporter: reporter, events: events}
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

  test "an opaque provider timeout preserves the answer without offering to replay its prompt", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    assert :ok = Session.subscribe(session)
    provider = provider_pid(session)
    assert :ok = Session.send_prompt(session, "Inspect the project")
    request_id = wait_for_request(provider)

    send(session, {:agent_provider_event, request_id, %Event.TextDelta{delta: "I found a file."}})

    send(
      session,
      {:agent_provider_event, request_id,
       %Event.Error{kind: :timeout, message: "The Antigravity response timed out."}}
    )

    send(session, {:agent_provider_event, request_id, %Event.AgentEnd{usage: nil}})

    assert_receive {:agent_event, ^session,
                    {:send_error_recovery_changed,
                     %SendErrorRecovery{kind: :open_messages, offer: offer, message_id: id}}}

    assert {:error, :stale_offer} = Session.retry_send_error(session, offer, id)
    assert {:assistant, "I found a file."} in Session.messages(session)
    assert {:system, error, :error} = Map.fetch!(Map.new(Session.messages_with_ids(session)), id)
    assert error =~ "timed out"
    assert error =~ "cannot verify whether this provider ran any tools"

    assert :ok = Session.send_prompt(session, "I checked; describe the file")
    refute wait_for_request(provider) == request_id
  end

  test "a level picked during a turn waits for the next request, like a native one", %{
    session: session
  } do
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon")
    :ok = Session.subscribe(session)
    provider = provider_pid(session)

    assert :ok = Session.send_prompt(session, "hello")
    request_id = wait_for_request(provider)

    assert :queued = Session.set_thinking_level(session, "high")
    snapshot = published(session)
    assert snapshot.provider_thinking_level == "medium"
    assert snapshot.provider_queued_thinking_level == "high"
    assert %{calls: []} = Call.state(provider)

    ui = UIState.new() |> UIState.project_connection(snapshot)
    assert ui.panel.thinking_level == "medium"

    send(provider, {:finish, request_id})
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    assert %{calls: [{:set_thinking_level, "high"}]} = Call.state(provider)

    assert %{provider_thinking_level: "high", provider_queued_thinking_level: nil} =
             published(session)
  end

  @tag :tmp_dir
  test "a restored conversation keeps its level until the model is reported, then shows its controls",
       %{registry: registry, reporter: reporter, events: events, tmp_dir: dir} do
    session_id = "levels-restore-#{System.unique_integer([:positive])}"
    first = start_persisted(registry, events, dir, session_id, :first)
    assert :ok = Session.set_provider(first, "levels_ext", model: "carbon")
    assert :ok = Session.set_thinking_level(first, "high")
    run_turn(first)
    :ok = stop_supervised(:first)

    # The extension has not reported its models yet when the conversation comes back.
    :ok = ProviderRegistry.report_models(registry, reporter, [])

    second = start_persisted(registry, events, nil, dir, :second)
    assert :ok = Session.load_session(second, session_id)
    assert %{model: "carbon", level: "high"} = Call.state(provider_pid(second))
    assert %{provider_model_label: nil, provider_model_name: "carbon"} = published(second)
    :ok = stop_supervised(:second)

    assert {:ok, %{provider_thinking_level: "high"}} = SessionStore.load(session_id, dir)

    third = start_persisted(registry, events, nil, dir, :third)
    assert :ok = Session.load_session(third, session_id)
    :ok = Session.subscribe(third)
    :ok = report_levels(registry, reporter)

    assert_receive {:agent_event, ^third,
                    {:connection_changed,
                     %{provider_model_label: "Gemini 4 Carbon", provider_thinking_level: "high"} =
                       snapshot}}

    assert snapshot.provider_thinking_levels == ["low", "medium", "high"]
  end

  @tag :tmp_dir
  test "an id saved with its level becomes the model and that level", %{
    registry: registry,
    reporter: reporter,
    events: events,
    tmp_dir: dir
  } do
    session = start_persisted(registry, events, nil, dir, :suffixed_live)
    assert :ok = Session.set_provider(session, "levels_ext", model: "carbon-high")

    assert %{provider_model_name: "carbon", provider_thinking_level: "high"} = published(session)
    assert %{model: "carbon", level: "high"} = Call.state(provider_pid(session))
    :ok = stop_supervised(:suffixed_live)

    # Saved before the extension reported levels, then restored once it has.
    :ok = ProviderRegistry.report_models(registry, reporter, [])
    session_id = "levels-suffix-#{System.unique_integer([:positive])}"
    first = start_persisted(registry, events, dir, session_id, :suffixed_first)
    assert :ok = Session.set_provider(first, "levels_ext", model: "carbon-high")
    run_turn(first)
    :ok = stop_supervised(:suffixed_first)

    :ok = report_levels(registry, reporter)
    restored = start_persisted(registry, events, nil, dir, :suffixed_restored)
    assert :ok = Session.load_session(restored, session_id)

    assert %{
             provider_model_name: "carbon",
             provider_model_label: "Gemini 4 Carbon",
             provider_thinking_level: "high"
           } = published(restored)
  end

  defp report_levels(registry, reporter) do
    ProviderRegistry.report_models(registry, reporter, [
      %{id: "carbon", name: "Gemini 4 Carbon", thinking_levels: ["high", "low", "medium"]}
    ])
  end

  defp start_persisted(registry, events, dir, session_id, child_id)

  defp start_persisted(registry, events, nil, dir, child_id),
    do:
      start_persisted(
        registry,
        events,
        dir,
        "fresh-#{System.unique_integer([:positive])}",
        child_id
      )

  defp start_persisted(registry, events, dir, session_id, child_id) do
    {:ok, session} =
      start_supervised(
        {Session,
         session_id: session_id,
         provider_registry: registry,
         events_registry: events,
         session_store_dir: dir,
         persist?: true,
         start_job_owner?: false,
         hooks_enabled?: false,
         credentials_configured_fn: fn -> false end,
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end},
        id: child_id
      )

    session
  end

  # A conversation is saved once it has a turn.
  defp run_turn(session) do
    :ok = Session.subscribe(session)
    provider = provider_pid(session)
    assert :ok = Session.send_prompt(session, "hello")
    send(provider, {:finish, wait_for_request(provider)})
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  defp wait_for_request(provider) do
    case Call.state(provider) do
      %{request_id: id} when is_binary(id) -> id
      _waiting -> wait_for_request(provider)
    end
  end

  defp published(session), do: Call.state(session).connection.published

  defp provider_pid(session),
    do: session |> Call.state() |> Map.fetch!(:provider) |> ProviderLifecycle.pid()
end
