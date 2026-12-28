defmodule MingaEditor.Agent.ProviderChoicesTest do
  # `/model` reads the application-wide provider registry, so these tests run alone: a provider
  # registered here would otherwise show up in another module's `/model` list.
  use ExUnit.Case, async: false

  import Minga.Test.ScopedInputHelpers

  alias MingaAgent.Provider.Status, as: ProviderStatus
  alias MingaAgent.Provider.StatusChangedEvent
  alias MingaAgent.ProviderRegistry
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Test.ModelPickerSession
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ProviderChoices
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Search
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item.Status, as: ItemStatus
  alias MingaEditor.UI.Theme
  alias MingaEditor.Viewport
  alias MingaEditor.VimState
  alias MingaAgent.ModelCandidate
  alias MingaAgent.Test.ModelSelectionFixture

  # A Session that lists `models` and accepts every model or provider change, telling its owner which.
  defmodule RecordingSession do
    use GenServer

    @type state :: {pid(), [ModelCandidate.t()]}

    @spec start_link(state()) :: GenServer.on_start()
    def start_link({owner, models}), do: GenServer.start_link(__MODULE__, {owner, models})

    @impl GenServer
    @spec init(state()) :: {:ok, state()}
    def init(state), do: {:ok, state}

    @impl GenServer
    @spec handle_call(term(), GenServer.from(), state()) :: {:reply, term(), state()}
    def handle_call(:get_available_models, _from, {_owner, models} = state),
      do: {:reply, {:ok, models}, state}

    def handle_call(:inference_route_context, _from, state),
      do: {:reply, {:error, :unsupported}, state}

    def handle_call({:set_model_for_target, _target, model}, _from, {owner, _} = state) do
      send(owner, {:session_changed, {:model, model}})
      {:reply, :ok, state}
    end

    def handle_call({:set_provider_for_target, _target, id, opts}, _from, {owner, _} = state) do
      send(owner, {:session_changed, {:provider, id, Keyword.get(opts, :model)}})
      {:reply, :ok, state}
    end
  end

  describe "the /model chooser" do
    test "lists registered external providers with their readiness and active state" do
      session = start_supervised!({ModelPickerSession, []})
      {id, reporter} = register_provider("Antigravity (ACP)")

      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})

      conn = %{connection(session) | provider_id: id}
      item = Enum.find(AgentModelSource.candidates(context(conn)), &(&1.id == {:provider, id}))

      assert item.label == "Antigravity (ACP)"
      assert item.group == "Antigravity (ACP)"
      assert item.description == "user@example.com"
      assert item.status == nil
      assert item.active
      assert item.meta.intent == {:provider, id}

      ExUnit.CaptureLog.capture_log(fn ->
        :ok = ProviderRegistry.report_status(reporter, {:unavailable, :not_signed_in, "Run: agy"})
      end)

      updated =
        connection(session)
        |> context()
        |> AgentModelSource.candidates()
        |> Enum.find(&(&1.id == {:provider, id}))

      assert updated.description == "Run: agy"
      assert updated.status == ItemStatus.new(:error, "Unavailable")
      refute updated.active

      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})
      recovered = Enum.find(AgentModelSource.candidates(context(conn)), &(&1.id == item.id))
      assert recovered.active
      assert recovered.status == nil
    end

    test "lists one row per reported model and switches to the selected one" do
      session = start_supervised!({ModelPickerSession, []})
      {id, reporter} = register_provider("Antigravity (ACP)")

      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})

      :ok =
        ProviderRegistry.report_models(reporter, [
          %{id: "claude-sonnet-4", name: "Claude Sonnet 4", description: "Fast coding"},
          %{id: "claude-opus-4", name: "Claude Opus 4", description: nil}
        ])

      conn = %{connection(session) | provider_id: id, provider_model_name: "claude-opus-4"}
      items = AgentModelSource.candidates(context(conn))

      refute Enum.any?(items, &(&1.id == {:provider, id}))

      sonnet = Enum.find(items, &(&1.id == {:provider_model, id, "claude-sonnet-4"}))
      opus = Enum.find(items, &(&1.id == {:provider_model, id, "claude-opus-4"}))

      assert sonnet.label == "Claude Sonnet 4"
      assert sonnet.group == "Antigravity (ACP)"
      assert sonnet.description == "user@example.com · Fast coding"
      assert sonnet.status == nil
      assert sonnet.search_text == "Antigravity (ACP) #{id} Claude Sonnet 4 claude-sonnet-4"
      refute sonnet.active
      assert sonnet.meta.intent == {:provider_model, id, "claude-sonnet-4"}

      assert opus.label == "Claude Opus 4"
      assert opus.description == "user@example.com"
      assert opus.active
      assert opus.status == nil

      {state, scheduler} = composer(conn)
      AgentModelSource.on_select(sonnet, state)
      assert switched_to(scheduler) == {:provider_model, id, "claude-sonnet-4"}
    end
  end

  describe "the /model list" do
    test "offers an unavailable provider with its reason, filters it by name, and Enter switches to it" do
      session = start_supervised!({RecordingSession, {self(), []}})
      {id, reporter} = register_provider("Antigravity")
      {other, _reporter} = register_provider("Elsewhere")

      ExUnit.CaptureLog.capture_log(fn ->
        :ok =
          ProviderRegistry.report_status(
            reporter,
            {:unavailable, :missing_binary, "Install the agy command-line tool."}
          )
      end)

      {state, scheduler} = composer(connection(session))
      state = state |> type("/model ") |> land_lookup(scheduler)

      assert "model #{id}" in completion(state).candidates
      assert "model #{other}" in completion(state).candidates

      state = type(state, "antigr")
      assert completion(state).candidates == ["model #{id}"]

      assert completion(state).slash_candidates == [
               {"Antigravity · agent provider", "Unavailable: Install the agy command-line tool."}
             ]

      # The plain completion query offers the same entry.
      expected = "model #{id}"

      assert [%{insert: ^expected}] =
               SlashCommand.completion_candidates(state, "model antigr")

      {:handled, _state} = walk_surface_handlers(state, 13, 0)
      assert switched_to(scheduler) == {:catalog_or_provider, id, {:provider, id}}
      assert_receive {:session_changed, {:provider, ^id, nil}}
    end

    test "offers each model a provider reports and switches to the chosen one" do
      session = start_supervised!({RecordingSession, {self(), []}})
      {id, reporter} = register_provider("Antigravity")
      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})

      :ok =
        ProviderRegistry.report_models(reporter, [
          %{id: "gemini-3-pro", name: "Gemini 3 Pro", description: "Most capable"},
          %{id: "gemini-3-flash", name: "Gemini 3 Flash"}
        ])

      {state, scheduler} = composer(connection(session))
      state = state |> type("/model gemini") |> land_lookup(scheduler)

      assert completion(state).candidates == [
               "model #{id}:gemini-3-pro",
               "model #{id}:gemini-3-flash"
             ]

      assert completion(state).slash_candidates == [
               {"Gemini 3 Pro · Antigravity", "Ready: user@example.com  Most capable"},
               {"Gemini 3 Flash · Antigravity", "Ready: user@example.com"}
             ]

      state = type(state, " flash")
      assert completion(state).candidates == []

      state = Enum.reduce(1..6, state, fn _, state -> backspace(state) end)
      {:handled, state} = walk_surface_handlers(state, 57_353, 0)
      {:handled, _state} = walk_surface_handlers(state, 13, 0)

      assert {:catalog_or_provider, _argument, {:provider_model, ^id, "gemini-3-flash"}} =
               switched_to(scheduler)

      assert_receive {:session_changed, {:provider, ^id, "gemini-3-flash"}}
    end

    test "shows a provider's new status while the list is open" do
      session = start_supervised!({ModelPickerSession, []})
      {id, reporter} = register_provider("Antigravity")

      {state, scheduler} = composer(connection(session))
      state = state |> type("/model antigr") |> land_lookup(scheduler)
      assert [{_label, "Checking…"}] = completion(state).slash_candidates

      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})

      event = %StatusChangedEvent{
        provider_id: id,
        display_name: "Antigravity",
        status: %ProviderStatus{availability: {:ready, "user@example.com"}}
      }

      assert {:noreply, state} =
               MingaEditor.handle_info(
                 {:minga_event, :agent_provider_status_changed, event},
                 state
               )

      assert [{_label, "Ready: user@example.com"}] = completion(state).slash_candidates
    end

    test "the same model from the catalog and from an extension stays apart by its provider prefix" do
      claude =
        ModelSelectionFixture.selection(
          request_provider: :anthropic,
          model_id: "claude-sonnet-4-5",
          display_name: "Claude Sonnet 4.5"
        )

      catalog = %ModelCandidate{selection: claude, current: false, favorite: false}
      session = start_supervised!({RecordingSession, {self(), [catalog]}})
      {id, reporter} = register_provider("Antigravity")
      :ok = ProviderRegistry.report_status(reporter, {:ready, "user@example.com"})

      :ok =
        ProviderRegistry.report_models(reporter, [
          %{id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5"}
        ])

      {state, scheduler} = composer(connection(session))
      state = state |> type("/model claude-sonnet") |> land_lookup(scheduler)

      catalog_id = MingaAgent.ModelSelection.id(claude)

      assert completion(state).candidates == [
               "model #{catalog_id}",
               "model #{id}:claude-sonnet-4-5"
             ]

      assert [{catalog_label, _}, {"Claude Sonnet 4.5 · Antigravity", _}] =
               completion(state).slash_candidates

      assert catalog_label == "Claude Sonnet 4.5"

      assert [%{group: "Anthropic API"}, %{group: "Agent providers"}] =
               completion(state).slash_presentation

      active_conn = %{
        connection(session)
        | provider_id: id,
          provider_model_name: "claude-sonnet-4-5"
      }

      {active_state, active_scheduler} = composer(active_conn)
      active_state = active_state |> type("/model claude-sonnet") |> land_lookup(active_scheduler)

      assert [%{group: "Anthropic API", tag: _}, %{group: "Agent providers", tag: "current"}] =
               completion(active_state).slash_presentation

      {{:model, "anthropic:claude-sonnet-4-5"}, state} =
        run_model(state, scheduler, "/model anthropic:claude-sonnet-4-5")

      assert_receive {:session_changed, {:model, "anthropic:claude-sonnet-4-5"}}

      {_intent, _state} = run_model(state, scheduler, "/model #{id}:claude-sonnet-4-5")
      assert_receive {:session_changed, {:provider, ^id, "claude-sonnet-4-5"}}
    end

    test "a catalog model with the same name wins, and the list names the provider explicitly" do
      gpt = ModelSelectionFixture.selection(model_id: "gpt-4o", display_name: "GPT-4o")
      catalog = %ModelCandidate{selection: gpt, current: false, favorite: false}
      session = start_supervised!({RecordingSession, {self(), [catalog]}})
      {id, reporter} = register_provider("Shadow")
      :ok = ProviderRegistry.report_models(reporter, [%{id: "gpt-4o", name: "GPT-4o"}])

      # The provider id is random, so give the catalog route the same provider name.
      shadowing = "#{id}:gpt-4o"

      {state, scheduler} = composer(connection(session))
      state = state |> type("/model gpt-4o") |> land_lookup(scheduler)
      assert "model #{shadowing}" in completion(state).candidates

      # A catalog route answering to `<id>:gpt-4o` makes the plain form ambiguous.
      shadow = ModelSelectionFixture.selection(model_id: "gpt-4o", model_provider: id)
      assert ProviderChoices.catalog_match?(shadowing, [shadow])
      choice = Enum.find(ProviderChoices.list(session), &(&1.provider_id == id))
      assert ProviderChoices.completion_argument(choice, [shadow]) == "agent:" <> shadowing

      # Bare `gpt-4o` is the catalog model, whatever extensions register.
      {{:model, "gpt-4o"}, state} = run_model(state, scheduler, "/model gpt-4o")
      assert_receive {:session_changed, {:model, "gpt-4o"}}

      # The explicit form always reaches the provider.
      assert {{:provider_model, ^id, "gpt-4o"}, _state} =
               run_model(state, scheduler, "/model agent:#{shadowing}")

      assert_receive {:session_changed, {:provider, ^id, "gpt-4o"}}
    end

    test "a plain provider argument goes to the catalog model when the catalog answers to it" do
      {id, reporter} = register_provider("Shadow")
      :ok = ProviderRegistry.report_models(reporter, [%{id: "gpt-4o", name: "GPT-4o"}])

      shadow = ModelSelectionFixture.selection(model_id: "gpt-4o", model_provider: id)
      catalog = %ModelCandidate{selection: shadow, current: false, favorite: false}
      session = start_supervised!({RecordingSession, {self(), [catalog]}})
      {state, scheduler} = composer(connection(session))
      argument = "#{id}:gpt-4o"

      {:ok, _state} = SlashCommand.execute(state, "/model #{argument}")

      assert {:catalog_or_provider, ^argument, {:provider_model, ^id, "gpt-4o"}} =
               switched_to(scheduler)

      assert_receive {:session_changed, {:model, ^argument}}
      refute_received {:session_changed, {:provider, _, _}}
    end

    test "a plain provider argument submitted before the catalog loads is decided once it can be read" do
      gpt = ModelSelectionFixture.selection(model_id: "gpt-4o", display_name: "GPT-4o")
      catalog = %ModelCandidate{selection: gpt, current: false, favorite: false}
      session = start_supervised!({RecordingSession, {self(), [catalog]}})
      {id, _reporter} = register_provider("Antigravity")
      {state, scheduler} = composer(connection(session))

      {:ok, _state} = SlashCommand.execute(state, "/model #{id}")
      assert {:catalog_or_provider, ^id, {:provider, ^id}} = switched_to(scheduler)
      assert_receive {:session_changed, {:provider, ^id, nil}}
    end

    test "a typed argument that names neither a provider nor a listed model goes to the catalog as before" do
      session = start_supervised!({RecordingSession, {self(), []}})
      _registered = register_provider("Antigravity")
      {state, scheduler} = composer(connection(session))

      {:ok, _state} = SlashCommand.execute(state, "/model openai:gpt-5")
      assert {:model, "openai:gpt-5"} = switched_to(scheduler)
    end

    test "a typed provider argument that is no longer listed says so instead of searching the catalog" do
      session = start_supervised!({ModelPickerSession, []})
      {state, _scheduler} = composer(connection(session))

      assert {:ok, state} = SlashCommand.execute(state, "/model agent:gone")

      assert state.shell_runtime.state.notice.message ==
               "No agent provider is listed as agent:gone. Type /model to see the ones you can switch to."
    end
  end

  defp register_provider(display_name) do
    suffix = System.unique_integer([:positive])
    id = "provider-choice-#{suffix}"
    source = {:extension, :"provider_choice_#{suffix}"}

    {:ok, reporter} =
      ProviderRegistry.register_with_reporter(
        id: id,
        source: source,
        module: Native,
        display_name: display_name
      )

    on_exit(fn -> ProviderRegistry.unregister_source(source) end)
    {id, reporter}
  end

  defp composer(%ConnectionSnapshot{target: %{session: session, session_id: id}} = connection) do
    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())
    scheduler = start_supervised!({EffectScheduler, task_supervisor: supervisor}, id: make_ref())
    :ok = EffectScheduler.attach(scheduler, self())

    state = base_state(keymap_scope: :agent, input_focused: true)
    ui = UIState.project_connection(state.workspace.agent_ui, connection)

    state =
      %{state | workspace: %{state.workspace | agent_ui: ui}}
      |> mount_conversation(session, id)

    {%{state | effect_scheduler: scheduler, frontend: %{state.frontend | rendering: :disabled}},
     scheduler}
  end

  defp connection(session) do
    %ConnectionSnapshot{
      target: ConnectionTarget.new(session, "fixture-agent", nil, make_ref()),
      credential_readiness: :configured,
      provider_phase: :running,
      model_selection: nil,
      operation: :idle,
      problem: nil
    }
  end

  defp context(%ConnectionSnapshot{target: %{session: session} = target} = snapshot) do
    %Context{
      buffers: %Buffers{},
      editing: VimState.new(),
      search: %Search{},
      viewport: Viewport.new(80, 24),
      agent_session: session,
      picker_ui: %{context: %{target: target, connection: snapshot, connection_prompt: nil}},
      capabilities: %{},
      theme: Theme.get!(:catppuccin_frappe)
    }
  end

  defp type(state, text) do
    Enum.reduce(String.to_charlist(text), state, fn cp, state ->
      {:handled, state} = walk_surface_handlers(state, cp, 0)
      state
    end)
  end

  defp backspace(state) do
    {:handled, state} = walk_surface_handlers(state, 127, 0)
    state
  end

  defp completion(state), do: state.workspace.agent_ui.panel.mention_completion

  defp land_lookup(state, scheduler) do
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, _}} = outcome}
    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)
    state
  end

  # The connection change the Session was asked for, once it applied.
  # Runs a `/model` command and hands its result back to the Editor, which frees the connection.
  defp run_model(state, scheduler, command) do
    {:ok, state} = SlashCommand.execute(state, command)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %{effect: %ConnectionAction{intent: intent}},
                      value: {:completed, :applied}
                    } = outcome}

    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)
    {intent, state}
  end

  defp switched_to(scheduler) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %{effect: %ConnectionAction{intent: intent}},
                      value: {:completed, :applied}
                    }}

    intent
  end
end
