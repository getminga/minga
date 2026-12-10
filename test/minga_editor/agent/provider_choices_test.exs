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
      assert item.status == ItemStatus.new(:ready, "Ready")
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
      assert sonnet.search_text == "Antigravity (ACP) #{id} Claude Sonnet 4 claude-sonnet-4"
      refute sonnet.active
      assert sonnet.meta.intent == {:provider_model, id, "claude-sonnet-4"}

      assert opus.label == "Claude Opus 4"
      assert opus.description == "user@example.com"
      assert opus.active

      {state, scheduler} = composer(conn)
      AgentModelSource.on_select(sonnet, state)
      assert switched_to(scheduler) == {:provider_model, id, "claude-sonnet-4"}
    end
  end

  describe "the /model list" do
    test "offers an unavailable provider with its reason, filters it by name, and Enter switches to it" do
      session = start_supervised!({ModelPickerSession, []})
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

      assert "model agent:#{id}" in completion(state).candidates
      assert "model agent:#{other}" in completion(state).candidates

      state = type(state, "antigr")
      assert completion(state).candidates == ["model agent:#{id}"]

      assert completion(state).slash_candidates == [
               {"Antigravity · agent provider", "Unavailable: Install the agy command-line tool."}
             ]

      # The plain completion query offers the same entry.
      assert [%{insert: "model agent:" <> ^id}] =
               SlashCommand.completion_candidates(state, "model antigr")

      {:handled, _state} = walk_surface_handlers(state, 13, 0)
      assert switched_to(scheduler) == {:provider, id}
    end

    test "offers each model a provider reports and switches to the chosen one" do
      session = start_supervised!({ModelPickerSession, []})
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
               "model agent:#{id}/gemini-3-pro",
               "model agent:#{id}/gemini-3-flash"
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
      assert switched_to(scheduler) == {:provider_model, id, "gemini-3-flash"}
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
      theme: Theme.get!(:doom_one)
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
  defp switched_to(scheduler) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %{effect: %ConnectionAction{intent: intent}},
                      value: {:completed, :applied}
                    }}

    intent
  end
end
