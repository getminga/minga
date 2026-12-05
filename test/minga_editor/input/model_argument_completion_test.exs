defmodule MingaEditor.Input.ModelArgumentCompletionTest do
  use ExUnit.Case, async: true

  import Minga.Test.ScopedInputHelpers

  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Input.MentionCompletion
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession

  defmodule DeferredModels do
    use GenServer
    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(owner), do: GenServer.start_link(__MODULE__, owner)
    @spec init(pid()) :: {:ok, pid()}
    @impl true
    def init(owner), do: {:ok, owner}

    @spec handle_call(:get_available_models, GenServer.from(), pid()) :: {:noreply, pid()}
    @impl true
    def handle_call(:get_available_models, from, owner) do
      send(owner, {:model_lookup, self(), from})
      {:noreply, owner}
    end
  end

  test "fallback lists models on a worker once and filters the latest typed argument" do
    session = start_supervised!({DeferredModels, self()})
    {state, scheduler} = composer(session)
    state = type(state, "/mo")
    {:handled, state} = walk_surface_handlers(state, 13, 0)
    state = type(state, "g")
    assert completion(state).candidates == []
    assert_receive {:model_lookup, ^session, from}, 1_000
    assert elem(from, 0) != self()

    state = type(state, "pt")
    assert completion(state).prefix == "model gpt"
    refute_received {:model_lookup, ^session, _}

    gpt = candidate("GPT-4o")
    claude = candidate("Claude Sonnet")
    GenServer.reply(from, {:ok, [gpt, claude]})
    state = land_lookup(state, scheduler)
    assert completion(state).candidates == ["model #{ModelSelection.id(gpt.selection)}"]

    # Editing against the fetched inventory never calls the Session again, even if the query
    # has no matches for a while.
    state = type(state, "x")
    assert completion(state).candidates == []
    {:handled, state} = walk_surface_handlers(state, 127, 0)
    assert completion(state).candidates == ["model #{ModelSelection.id(gpt.selection)}"]
    refute_receive {:model_lookup, ^session, _}, 50
  end

  test "identical display labels do not change the selected exact route when filtering" do
    session = start_supervised!({DeferredModels, self()})
    {state, scheduler} = composer(session)
    state = type(state, "/model ")
    assert_receive {:model_lookup, ^session, from}, 1_000

    candidates =
      for id <- ["gpt-first", "gpt-second"] do
        selection = ModelSelectionFixture.selection(model_id: id, display_name: "Shared")
        %ModelCandidate{selection: selection, current: false, favorite: false}
      end

    GenServer.reply(from, {:ok, candidates})
    state = land_lookup(state, scheduler)
    assert [first, second] = completion(state).candidates
    assert first != second
    assert [{label, _}, {second_label, _}] = completion(state).slash_candidates
    assert label == second_label

    {:handled, state} = walk_surface_handlers(state, 57_353, 0)
    state = type(state, "gpt")
    assert Enum.at(completion(state).candidates, completion(state).selected) == second

    {:handled, state} = walk_surface_handlers(state, 9, 0)
    assert MingaEditor.Agent.PromptBuffer.input_text(state.workspace.agent_ui) == "/#{second} "
    assert completion(state) == nil
  end

  test "dismissal while a fallback lookup is pending does not swallow Enter or reopen the popup" do
    session = start_supervised!({DeferredModels, self()})
    {state, scheduler} = composer(session)
    state = type(state, "/model gpt")
    assert_receive {:model_lookup, ^session, from}, 1_000
    assert completion(state).candidates == []

    assert {:passthrough, dismissed} = MentionCompletion.handle_key(state, 13, 0)
    assert completion(dismissed) == nil
    GenServer.reply(from, {:ok, [candidate("GPT-4o")]})
    dismissed = land_lookup(dismissed, scheduler)
    assert completion(dismissed) == nil
  end

  test "an active native argument with no matches gets suggestions as discovery completes" do
    owner = self()
    suffix = System.unique_integer([:positive])
    events = :"model_argument_events_#{suffix}"
    routes = :"model_argument_routes_#{suffix}"
    start_supervised!({Registry, keys: :duplicate, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: routes, events: events})
    :ok = Minga.Events.subscribe(:agent_model_discovery_changed, registry: events)

    session =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         persist?: false,
         hooks_enabled?: false,
         model: "openai:no-such-model",
         events_registry: events,
         credentials_snapshot_fn: fn -> Snapshot.new(%{"openai" => :env}, nil) end,
         provider_opts: [
           mcp_enabled?: false,
           model_resolver_opts:
             Keyword.merge(ModelSelectionFixture.resolver_opts(),
               inference_routes: routes,
               apple_availability_fn: fn ->
                 send(owner, {:apple_probe, self()})

                 receive do
                   :ready -> {:ok, 4_096}
                 end
               end
             )
         ]}
      )

    _initial = await_provider(session, :openai)
    assert_receive {:apple_probe, probe}, 1_000
    {state, _scheduler} = composer(session)
    hidden = type(state, "/model apple")
    assert completion(hidden).prefix == "model apple"
    assert completion(hidden).candidates == []

    {state, _scheduler} = composer(session)
    visible = type(state, "/model ")
    assert [api_insert] = completion(visible).candidates

    {state, remote_scheduler} = composer(session)
    remote = state |> remote_attachment(session) |> type("/model ")
    remote = land_lookup(remote, remote_scheduler)
    assert completion(remote).candidates == [api_insert]

    {state, pending_scheduler} = composer(session)
    pending = state |> remote_attachment(session) |> type("/model ")

    assert_receive {:effect_result, ^pending_scheduler,
                    %Outcome{value: {:completed, _}} = obsolete},
                   1_000

    send(probe, :ready)
    event = await_provider(session, :apple)
    assert {:noreply, ^hidden} = MingaEditor.handle_info(discovery_event(self()), hidden)
    assert {:noreply, updated} = MingaEditor.handle_info(event, hidden)
    assert completion(updated).prefix == "model apple"
    assert [apple_insert] = completion(updated).candidates
    assert apple_insert != api_insert

    assert {:noreply, visible} = MingaEditor.handle_info(event, visible)
    assert MapSet.new(completion(visible).candidates) == MapSet.new([api_insert, apple_insert])
    assert Enum.at(completion(visible).candidates, completion(visible).selected) == api_insert

    assert {:ok, rows, _, revision} = Session.remote_cached_available_models(session)
    ids = Enum.map(rows, &ModelSelection.id(&1.selection))

    remote_event =
      {:remote_agent_event, self(), session, {:model_discovery_updated, revision, ids}}

    wrong_endpoint =
      {:remote_agent_event, session, session, {:model_discovery_updated, revision, ids}}

    assert {:noreply, ^remote} = MingaEditor.handle_info(wrong_endpoint, remote)
    assert {:noreply, remote} = MingaEditor.handle_info(remote_event, remote)
    assert completion(remote).candidates == [api_insert]

    assert {:noreply, pending} = MingaEditor.handle_info(remote_event, pending)

    assert {:noreply, pending} =
             MingaEditor.handle_info({:effect_result, pending_scheduler, obsolete}, pending)

    assert completion(pending).candidates == []

    pending = land_lookup(pending, pending_scheduler)
    remote = land_lookup(remote, remote_scheduler)
    insertions = Enum.map(ids, &"model #{&1}")
    assert MapSet.new(completion(pending).candidates) == MapSet.new(insertions)
    assert MapSet.new(completion(remote).candidates) == MapSet.new(insertions)
    assert Enum.at(completion(remote).candidates, completion(remote).selected) == api_insert

    # Replayed older authority events cannot displace the current model rows.
    assert {:noreply, ^remote} =
             MingaEditor.handle_info(
               {:remote_agent_event, self(), session, {:model_discovery_updated, revision, []}},
               remote
             )

    {:handled, dismissed} = MentionCompletion.handle_key(updated, 27, 0)
    assert {:noreply, ^dismissed} = MingaEditor.handle_info(event, dismissed)
    assert completion(dismissed) == nil
  end

  defp composer(session) do
    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())
    scheduler = start_supervised!({EffectScheduler, task_supervisor: supervisor}, id: make_ref())
    :ok = EffectScheduler.attach(scheduler, self())

    state =
      base_state(keymap_scope: :agent, input_focused: true)
      |> mount_conversation(session)

    {%{state | effect_scheduler: scheduler, frontend: %{state.frontend | rendering: :disabled}},
     scheduler}
  end

  defp remote_attachment(state, session) do
    id = state.last_conversation
    driver = %Attachment{pid: self(), id: id, session: session, capability: make_ref()}

    Conversations.update(state, id, fn conversation ->
      conversation
      |> Conversation.set_remote_session(RemoteSession.new("loopback", id, :connected))
      |> Conversation.set_remote_driver(driver)
    end)
  end

  defp type(state, text) do
    Enum.reduce(String.to_charlist(text), state, fn cp, state ->
      {:handled, state} = walk_surface_handlers(state, cp, 0)
      state
    end)
  end

  defp completion(state), do: state.workspace.agent_ui.panel.mention_completion

  defp candidate(name) do
    selection =
      ModelSelectionFixture.selection(
        model_id: String.replace(name, " ", "-"),
        display_name: name
      )

    %ModelCandidate{selection: selection, current: false, favorite: false}
  end

  defp land_lookup(state, scheduler) do
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _}} = outcome}, 1_000
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)
    state
  end

  defp discovery_event(session),
    do: {:minga_event, :agent_model_discovery_changed, %{session: session}}

  defp await_provider(session, provider) do
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^session}} = event,
                   5_000

    case Session.cached_available_models(session) do
      {:ok, models, _notice, _token} ->
        if Enum.any?(models, &(&1.selection.route.request_provider == provider)),
          do: event,
          else: await_provider(session, provider)

      :unavailable ->
        await_provider(session, provider)
    end
  end
end
