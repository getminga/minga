defmodule MingaEditor.UI.Picker.AgentModelSourceTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.CodexModels
  alias MingaAgent.InferenceRoute.Status
  alias MingaAgent.InferenceRoute.StatusChangedEvent
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelDiscovery
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.ApiKey
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Providers.Native
  alias MingaAgent.Session
  alias MingaAgent.Test.FixtureInferenceRoute
  alias MingaAgent.Test.ModelPickerSession
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.RuntimeState
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.UsageLimit
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ConnectionSetup
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.{Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.State.Search
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.AgentConnectionSource
  alias MingaEditor.UI.Picker.AgentModelLevelSource
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item.Status, as: ItemStatus
  alias MingaEditor.UI.Theme
  alias MingaEditor.Viewport
  alias MingaEditor.VimState
  alias MingaEditor.{Window, WindowTree}

  defmodule RejectingSession do
    use GenServer

    @spec start_link({[ModelCandidate.t()], String.t()}) :: GenServer.on_start()
    def start_link(fixture), do: GenServer.start_link(__MODULE__, fixture)

    @impl GenServer
    def init(message), do: {:ok, message}

    @impl GenServer
    def handle_call(:inference_route_context, _from, fixture),
      do: {:reply, {:error, :unsupported}, fixture}

    def handle_call(:get_available_models, _from, {candidates, _message} = fixture),
      do: {:reply, {:ok, candidates}, fixture}

    def handle_call(
          {:set_model_for_target, %ConnectionTarget{session: session}, _selection},
          _from,
          {_candidates, message} = fixture
        )
        when session == self(), do: {:reply, {:error, message}, fixture}
  end

  test "the chooser status names a specific startup resolution failure and keeps the plain no-model label" do
    session = start_supervised!({RejectingSession, {[], "unused"}})
    missing = {:model_not_found, "openai:no-such-model"}

    unresolved = %{
      connection(session)
      | credential_readiness: :unconfigured,
        provider_phase: :stopped,
        problem: {:resolution, missing}
    }

    assert {:ok, _items, %{status: status}} = AgentModelSource.async_fetch(context(unresolved, 1))
    assert status == ModelResolver.message(missing)
    assert status =~ "openai:no-such-model"

    no_model = %{unresolved | problem: {:resolution, :no_available_model}}

    assert {:ok, _items,
            %{status: "Choose a model or connect a provider. Your draft will not be sent."}} =
             AgentModelSource.async_fetch(context(no_model, 1))
  end

  test "a current API model keeps its mark without a badge and shows its price and context" do
    selection =
      ModelSelectionFixture.selection(
        model_provider: "openai",
        model_id: "gpt-4",
        display_name: "GPT-4",
        base_url: "https://api.openai.com/v1",
        transport: "http",
        reasoning: %{effort: "low", options: ["off", "low", "high"]},
        limits: %{context: 128_000, input: nil, output: 8_192, request_output: 2_048},
        capabilities: %{tools: true, images: false, streaming: :unknown},
        cost: %{input: 2.5, output: 10}
      )

    candidate = %ModelCandidate{selection: selection, favorite: true, current: true}
    session = start_supervised!({ModelPickerSession, [candidate]})

    assert [item] = model_items(context(connection(session), 1))
    assert item.id == ModelSelection.id(selection)
    assert item.active
    assert item.annotation == "★ favorite"
    assert item.status == nil

    # The route is the row's group and comparable details live in aligned columns. Only a capability
    # the model lacks is named in description; supported and unknown ones are not.
    assert item.group == "OpenAI API"
    assert item.columns == {"$2.5/10 per MTok", "128k ctx", "thinking low"}
    assert item.description == "no images"
    assert item.search_text =~ "OpenAI API"

    # The exact endpoint and credential stay searchable without filling the row.
    assert item.search_text =~ "https://api.openai.com/v1/chat/completions"
    assert item.search_text =~ "openai:env"
  end

  test "Apple discovery updates the chooser and selection still checks readiness" do
    owner = self()
    events = discovery_events()

    session =
      start_supervised!(
        {Session,
         provider: Native,
         persist?: false,
         hooks_enabled?: false,
         events_registry: events,
         credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
         provider_opts: [
           mcp_enabled?: false,
           apple_counter: fn _texts, candidates, _tools, _reserve ->
             {:ok, %{counts: Enum.map(candidates, fn _candidate -> 1_600 end), context: 4_096}}
           end,
           model_resolver_opts: [
             inference_routes: private_routes(),
             models: [],
             apple_availability_fn: fn ->
               send(owner, {:apple_probe, self()})

               receive do
                 {:finish_apple_probe, result} -> result
               end
             end
           ]
         ]}
      )

    assert_receive {:apple_probe, worker}
    assert worker not in [self(), session]
    await_snapshot(session, fn models, _notice -> models == [] end)
    %{connection: connection} = Session.editor_snapshot(session)
    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    {state, _workspace_id} = editor_state(connection, "unknown", scheduler)

    assert {:ok, opened} = SlashCommand.execute(state, "/model")
    assert {:ok, opened} = land_fetch(opened, scheduler)
    refute Enum.any?(picker_ui(opened).picker.items, &model_choice?/1)
    assert Enum.any?(picker_ui(opened).picker.items, &(&1.label == "Retry current connection"))

    send(worker, {:finish_apple_probe, {:ok, 4_096}})

    await_snapshot(session, fn models, _notice ->
      Enum.any?(models, &(&1.selection.route.request_provider == :apple))
    end)

    assert {:noreply, opened} = MingaEditor.handle_info(discovery_event(session), opened)
    assert {:ok, opened} = land_fetch(opened, scheduler)
    assert [apple] = Enum.filter(picker_ui(opened).picker.items, &model_choice?/1)
    assert apple.label == "Apple Intelligence (On Device)"
    assert apple.status == nil
    assert apple.group == "On device"

    assert apple.columns == {"", "4k ctx", "no thinking controls"}

    assert apple.description ==
             "compact file tools, no images, instruction files only if they fit"

    assert [completion] = SlashCommand.completion_candidates(opened, "model apple")
    assert completion.insert == "model #{apple.id}"
    assert completion.group == "On device"
    assert completion.description == "4k context"
    refute_received {:apple_probe, _}

    opened = AgentModelSource.on_select(apple, opened)

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      request: %Request{id: reject_id, resource: {:agent_connection, ^session}},
                      value: :running
                    }}

    assert_receive {:apple_probe, rejection_worker}
    assert rejection_worker not in [owner, session]
    send(rejection_worker, {:finish_apple_probe, {:error, :disabled}})

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %Request{id: ^reject_id}, value: {:failed, message}} =
                      rejected}

    assert message =~ "Enable it in System Settings"
    assert Session.model_selection(session) == nil

    assert {:noreply, opened} =
             MingaEditor.handle_info({:effect_result, scheduler, rejected}, opened)

    refute opened.workspace.agent_ui.panel.model_name == apple.label
  end

  describe "connection actions" do
    # An API-key route with a stored key and a signed-in ChatGPT route.
    defp connected_candidates do
      api =
        ModelSelectionFixture.selection(
          model_id: "gpt-4o",
          display_name: "GPT-4o",
          credential: ApiKey.new("openai", :file)
        )

      codex =
        ModelSelectionFixture.selection(
          request_provider: :openai_codex,
          model_id: "gpt-5",
          display_name: "GPT-5"
        )

      for selection <- [api, codex],
          do: %ModelCandidate{selection: selection, favorite: false, current: false}
    end

    test "a ChatGPT route at its usage limit shows the limit chip with its reset, and stays selectable" do
      [api, codex] = connected_candidates()

      limit = %MingaAgent.UsageLimit{
        service: "ChatGPT",
        plan: "pro",
        window_minutes: 10_080,
        resets_at: DateTime.add(DateTime.utc_now(), 2 * 86_400)
      }

      limited = ModelCandidate.limited_by(codex, limit)
      session = start_supervised!({ModelPickerSession, [api, limited]})
      ctx = context(connection(session), 1)
      [api_row, codex_row | _connections] = AgentModelSource.candidates(ctx)

      assert api_row.status == nil
      assert codex_row.status == ItemStatus.new(:error, "Limit reached")
      assert codex_row.description =~ ~r/\A7d limit resets \w{3} \d{1,2}:\d{2} (AM|PM)/

      # Choosing it still works: it opens its thinking levels, as any model with more than one does.
      assert {:stay_open, {:nested, AgentModelLevelSource, %{choice: %{levels: [_, _ | _]}}}} =
               AgentModelSource.selection_disposition(codex_row, ctx.picker_ui.context)

      # A limit without a known reset names no time.
      unknown = ModelCandidate.limited_by(codex, MingaAgent.UsageLimit.unknown("ChatGPT"))
      session = start_supervised!({ModelPickerSession, [unknown]}, id: :unknown_reset)
      [row | _connections] = AgentModelSource.candidates(context(connection(session), 1))
      assert row.status == ItemStatus.new(:error, "Limit reached")
      assert row.description == "plan limit"
    end

    test "an expired limit on a cached candidate does not badge the current model" do
      [_api, codex] = connected_candidates()

      limit = %UsageLimit{
        service: "ChatGPT",
        plan: "pro",
        window_minutes: 10_080,
        resets_at: ~U[2020-01-01 00:00:00Z]
      }

      cached = ModelCandidate.limited_by(%{codex | current: true}, limit)
      session = start_supervised!({ModelPickerSession, [cached]})

      assert [row] = model_items(context(connection(session), 1))
      assert row.active
      assert row.status == nil
      refute row.description =~ "limit"
    end

    @tag :tmp_dir
    test "fresh cached reads and picker publications use committed limits while rebuilding is held",
         %{tmp_dir: dir} do
      registry = private_routes()
      session = self()
      oauth = OAuth.new("picker-account", Path.join(dir, "oauth.json"))

      opts = [
        config: %MingaAgent.Config{},
        events_registry: discovery_events(),
        snapshot_fn: fn -> Snapshot.new(%{"openai" => :env}, oauth) end,
        resolver_opts:
          Keyword.merge(ModelSelectionFixture.resolver_opts(),
            inference_routes: registry,
            apple_availability_fn: fn -> {:error, :unsupported} end,
            codex_fetch_fn: fn credential, _opts ->
              CodexModels.from_response(credential, %{
                "models" => [%{"slug" => "test-model", "visibility" => "list"}]
              })
            end
          )
      ]

      assert {:ok, [_, _] = rows, nil, _} = ModelDiscovery.await(session, nil, opts)
      api = Enum.find(rows, &(&1.selection.route.request_provider == :openai))
      codex = Enum.find(rows, &(&1.selection.route.request_provider == :openai_codex))
      ModelDiscovery.selection_changed(session, codex.selection)

      unrelated = UsageLimit.unknown("OpenAI")
      :ok = InferenceRouteRegistry.usage_limit_observed(registry, api.selection, unrelated)
      limit = UsageLimit.unknown("ChatGPT")
      ctx = context(connection(session), 1)
      api_id = ModelSelection.id(api.selection)
      codex_id = ModelSelection.id(codex.selection)

      for {mutate, expected, status} <- [
            {fn ->
               InferenceRouteRegistry.usage_limit_observed(registry, codex.selection, limit)
             end, limit, ItemStatus.new(:error, "Limit reached")},
            {fn -> InferenceRouteRegistry.usage_limit_lifted(registry, codex.selection) end, nil,
             nil}
          ] do
        assert {:ok, before, nil, old_token} = ModelDiscovery.await(session, nil, opts)
        assert ModelDiscovery.current?(session, old_token)
        assert {:ok, ^before, nil, _publication} = ModelDiscovery.remote_cached(session)

        with_held_discovery_rebuild(registry, mutate, fn ->
          refute ModelDiscovery.current?(session, old_token)
          assert {:ok, fresh, nil, token} = Session.cached_available_models(session)
          assert ModelDiscovery.current?(session, token)
          assert {:ok, ^fresh, nil, _publication} = ModelDiscovery.remote_cached(session)

          # The old resident inventory is still published, but its exact rows now carry the owner's facts.
          assert fresh ==
                   Enum.map(before, fn
                     %{selection: selection} = candidate when selection == codex.selection ->
                       %{candidate | usage_limit: expected}

                     candidate ->
                       candidate
                   end)

          assert {:ok, items, %{model_discovery: {^session, ^token}} = meta} =
                   AgentModelSource.async_fetch(ctx)

          formatted = {:ok, items, Candidate.from_items(items), meta}
          assert AgentModelSource.for_publication(formatted, session) == formatted

          model_rows = Map.new(Enum.filter(items, &model_choice?/1), &{&1.id, &1})
          assert map_size(model_rows) == 2
          assert model_rows[api_id].status == ItemStatus.new(:error, "Limit reached")
          assert model_rows[codex_id].status == status
          assert model_rows[codex_id].active
          assert model_rows[codex_id].meta.intent == {:model, codex.selection}
        end)

        assert {:ok, settled, nil, token} = ModelDiscovery.await(session, nil, opts)
        assert ModelDiscovery.current?(session, token)
        assert Enum.find(settled, &(&1.selection == codex.selection)).usage_limit == expected
      end
    end

    test "with a usable model, /model lists the models and one row for connection actions" do
      session = start_supervised!({ModelPickerSession, connected_candidates()})
      ctx = context(connection(session), 1)
      items = AgentModelSource.candidates(ctx)

      assert Enum.map(items, & &1.label) == ["GPT-4o", "GPT-5", "Connect another provider…"]
      assert connect_row(items).status == nil
      # Each route is a section; the connection row sits in its own trailing section.
      assert Enum.map(items, & &1.group) == ["OpenAI API", "ChatGPT", "Connections"]
      refute Enum.at(items, 1).description =~ "ChatGPT"

      child = items |> connect_row() |> child_items(ctx)
      labels = Enum.map(child, & &1.label)

      # Connected providers offer account actions instead of a first sign-in.
      refute "Sign in with ChatGPT" in labels
      refute "Connect openai with API key" in labels

      for label <- [
            "Sign in to ChatGPT again",
            "Sign in to ChatGPT again manually",
            "Sign out of ChatGPT",
            "Replace openai API key",
            "Remove openai API key",
            "Connect anthropic with API key",
            "Retry current connection"
          ] do
        assert label in labels, "missing #{label} in #{inspect(labels)}"
      end

      intents = Map.new(child, &{&1.label, &1.meta.intent})
      assert intents["Sign in to ChatGPT again"] == {:connect, :oauth_browser}
      assert intents["Sign out of ChatGPT"] == {:sign_out, "openai_codex"}
      assert intents["Replace openai API key"] == {:connect, {:api_key, "openai"}}
      assert intents["Remove openai API key"] == {:sign_out, "openai"}

      groups = Map.new(child, &{&1.label, &1.group})
      assert groups["Sign out of ChatGPT"] == "ChatGPT"
      assert groups["Remove openai API key"] == "API keys"
      assert groups["Connect anthropic with API key"] == "API keys"
      assert groups["Retry current connection"] == "Connection"

      assert child |> Enum.map(& &1.group) |> Enum.dedup() == [
               "ChatGPT",
               "API keys",
               "Connection"
             ]

      signed_in = Enum.find(child, &(&1.label == "Sign in to ChatGPT again"))
      assert signed_in.status == ItemStatus.new(:ready, "Signed in")
    end

    test "with no listed model, the connection actions stay in /model as first-run setup" do
      session = start_supervised!({ModelPickerSession, []})

      labels =
        context(connection(session), 1) |> AgentModelSource.candidates() |> Enum.map(& &1.label)

      assert Enum.take(labels, 2) == ["Sign in with ChatGPT", "Sign in with ChatGPT manually"]
      assert "Connect openai with API key" in labels
      assert Enum.take(labels, -1) == ["Retry current connection"]
      refute "Connect another provider…" in labels
    end

    test "a setup in progress stays in /model beside the models" do
      session = start_supervised!({ModelPickerSession, connected_candidates()})
      connecting = %{connection(session) | operation: {:connecting, make_ref()}}
      labels = context(connecting, 1) |> AgentModelSource.candidates() |> Enum.map(& &1.label)

      assert labels == ["GPT-4o", "GPT-5", "Cancel connection setup", "Connect another provider…"]

      groups = context(connecting, 1) |> AgentModelSource.candidates() |> Enum.map(& &1.group)
      assert groups == ["OpenAI API", "ChatGPT", "Setup in progress", "Connections"]
    end

    test "Escape in the connection picker returns to /model with its query and selection" do
      session = start_supervised!({ModelPickerSession, connected_candidates()})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, _workspace_id} = editor_state(connection(session), "GPT-4o", scheduler)

      assert {:ok, state} = SlashCommand.execute(state, "/model")
      assert {:ok, state} = land_fetch(state, scheduler)
      connect_id = {:connection, :connect_another_provider}

      state =
        PickerUI.update_picker(state, fn ps ->
          picker = Picker.filter(ps.picker, "connect")
          PickerState.update_picker(ps, Picker.select_id(picker, connect_id))
        end)

      state = PickerUI.handle_key(state, 13, 0)
      assert %{source: AgentConnectionSource, load_status: :loading} = picker_ui(state)
      assert picker_ui(state).picker.query == ""
      assert {:ok, state} = land_fetch(state, scheduler)
      assert Enum.any?(picker_ui(state).picker.items, &(&1.label == "Sign out of ChatGPT"))

      state = PickerUI.handle_key(state, 27, 0)
      model_picker = picker_ui(state)

      assert model_picker.source == AgentModelSource
      assert model_picker.load_status == :ready
      assert model_picker.picker.query == "connect"
      assert Picker.selected_id(model_picker.picker) == connect_id

      # The rows come back as they were; returning does not discover models again.
      assert Enum.map(model_picker.picker.items, & &1.label) ==
               ["GPT-4o", "GPT-5", "Connect another provider…"]

      refute_receive {:effect_result, ^scheduler, _outcome}, 50
    end

    test "a route status change while the connection picker is open lists /model again on Escape" do
      session = start_supervised!({ModelPickerSession, connected_candidates()})
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, _workspace_id} = editor_state(connection(session), "GPT-4o", scheduler)

      assert {:ok, state} = SlashCommand.execute(state, "/model")
      assert {:ok, state} = land_fetch(state, scheduler)
      connect_id = {:connection, :connect_another_provider}

      state =
        PickerUI.update_picker(state, fn ps ->
          picker = Picker.filter(ps.picker, "connect")
          PickerState.update_picker(ps, Picker.select_id(picker, connect_id))
        end)

      state = PickerUI.handle_key(state, 13, 0)
      assert {:ok, state} = land_fetch(state, scheduler)

      # The event arrives while the child is open; the child itself is not listed again.
      state = AgentModelSource.route_status_changed(state)
      assert picker_ui(state).source == AgentConnectionSource
      assert picker_ui(state).load_status == :ready
      refute_receive {:effect_result, ^scheduler, _outcome}, 50

      state = PickerUI.handle_key(state, 27, 0)
      assert %{source: AgentModelSource, load_status: :loading} = picker_ui(state)
      assert %{rows: :current} = picker_ui(state).context

      assert {:ok, state} = land_fetch(state, scheduler)
      model_picker = picker_ui(state)
      assert model_picker.load_status == :ready
      assert model_picker.picker.query == "connect"
      assert Picker.selected_id(model_picker.picker) == connect_id
    end
  end

  describe "contributed model routes" do
    setup do
      registry = :"picker_inference_routes_#{System.unique_integer([:positive])}"
      start_supervised!({InferenceRouteRegistry, name: registry})

      for {id, name} <- [{"fixture", "Fixture Route"}, {"offline", "Offline Route"}] do
        {:ok, _reporter} =
          InferenceRouteRegistry.register(registry,
            source: {:extension, :fixture_bridge},
            id: id,
            module: FixtureInferenceRoute,
            display_name: name
          )
      end

      %{registry: registry}
    end

    test "signed-out routes hide model rows and emit one searchable Connections entry",
         %{
           registry: registry
         } do
      InferenceRouteRegistry.refresh_availability(registry)

      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      all_items = AgentModelSource.candidates(context(connection(session), 1))
      items = Enum.filter(all_items, &model_choice?/1)
      ready = Enum.find(items, &(&1.group == "Fixture Route"))
      refute Enum.any?(items, &(&1.group == "Offline Route"))

      assert ready.label == "Fixture Model"
      assert ready.status == nil
      assert ready.columns == {"", "200k ctx", "thinking off"}

      assert ready.description ==
               "fixture@example.com · checking plan usage · tools, images, streaming"

      assert [offline_conn] =
               Enum.filter(
                 all_items,
                 &(&1.group == "Connections" and &1.label == "Offline Route")
               )

      assert offline_conn.status == ItemStatus.new(:error, "Not signed in")
      assert offline_conn.description =~ FixtureInferenceRoute.remedy()
      assert offline_conn.description =~ "Select to re-check."
      assert Enum.all?(items, &(request_provider(&1) == :contributed))
    end

    test "routes that are not ready keep the connection actions in /model", %{registry: registry} do
      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      items = AgentModelSource.candidates(context(connection(session), 1))

      # Neither route was checked, so no listed model can be used yet.
      assert Enum.any?(items, &model_choice?/1)
      assert "Sign in with ChatGPT" in Enum.map(items, & &1.label)
      refute "Connect another provider…" in Enum.map(items, & &1.label)
    end

    test "contributed rows are runtime-gated discovery that a superseded fetch drops", %{
      registry: registry
    } do
      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      items = model_items(context(connection(session), 1))
      assert items != []
      validity = :atomics.new(1, [])

      assert {:ok, [], [], %{}} =
               AgentModelSource.for_publication(
                 {:ok, items, [], %{model_discovery: {session, validity}}},
                 session
               )
    end

    test "selecting a transiently unavailable route keeps the active model and emits one group notice",
         %{registry: registry} do
      {:ok, reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :transient_bridge},
          id: "transient",
          module: FixtureInferenceRoute,
          display_name: "Transient Route"
        )

      remedy = "Claude Code timed out. Try again."

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :unreachable, remedy}
        )

      session =
        start_supervised!(
          {Session,
           provider: Native,
           persist?: false,
           hooks_enabled?: false,
           credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
           provider_opts: [
             mcp_enabled?: false,
             model_resolver_opts: [
               models: [],
               inference_routes: registry,
               apple_availability_fn: fn -> {:error, :unsupported} end
             ]
           ]}
        )

      assert {:ok, _, _, _} = Session.discover_available_models(session)
      :ok = Minga.Events.subscribe(:agent_model_discovery_changed)

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :unreachable, remedy}
        )

      await_snapshot(session, fn models, _notice ->
        Enum.any?(models, fn m ->
          m.inference_route && m.inference_route.display_name == "Transient Route" &&
            m.inference_route.status.availability == {:unavailable, :unreachable, remedy}
        end)
      end)

      %{connection: connection} = Session.editor_snapshot(session)
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, workspace_id} = editor_state(connection, "Prior Model", scheduler)

      assert {:ok, all_items, meta} =
               AgentModelSource.async_fetch(context(connection, workspace_id))

      transient = Enum.find(all_items, &(&1.group == "Transient Route"))
      assert transient.disabled == true
      assert transient.status == nil
      assert transient.columns == {"", "200k ctx", "thinking off"}
      refute transient.description =~ remedy

      assert Enum.any?(meta.group_notices, fn notice ->
               notice.group == "Transient Route" and
                 notice.status == "Unavailable" and
                 notice.status_tone == :error and
                 notice.message == remedy
             end)

      state = AgentModelSource.on_select(transient, state)

      assert_receive {:effect_result, ^scheduler, %Outcome{value: {:failed, message}} = outcome}

      assert message == remedy
      assert Session.model_selection(session) == nil

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert state.workspace.agent_ui.panel.model_name == "Prior Model"
      assert state.shell_runtime.state.notice.message == remedy
    end

    test "no-subscription route hides models, keeps one searchable Connections entry, and avoids sign-in copy",
         %{registry: registry} do
      remedy =
        "Your Claude account does not have an active Claude Code subscription. Manage your subscription, then re-check."

      {:ok, reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :claude_bridge_test},
          id: "claude_bridge",
          module: FixtureInferenceRoute,
          display_name: "Claude (subscription)",
          short_name: "Claude",
          setup_action: %{
            label: "Use Claude subscription (Claude Code)",
            description: "Sign in with Claude Code."
          }
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :no_subscription, remedy}
        )

      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})

      assert {:ok, items, _meta} = AgentModelSource.async_fetch(context(connection(session), 1))
      refute Enum.any?(items, &(&1.group == "Claude (subscription)" and model_choice?(&1)))

      assert [conn] =
               Enum.filter(
                 items,
                 &(&1.group == "Connections" and &1.id == {:route_setup, "claude_bridge"})
               )

      assert conn.label == "Claude (subscription)"
      assert conn.status == ItemStatus.new(:error, "No subscription")
      assert conn.description =~ remedy
      refute conn.description =~ "claude auth login"
      assert conn.search_text =~ "Claude"
    end

    test "active chat using a hidden route keeps its identity and explains why it cannot send",
         %{registry: registry} do
      remedy =
        "Your Claude account does not have an active Claude Code subscription. Manage your subscription, then re-check."

      {:ok, reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :claude_bridge_active},
          id: "claude_active",
          module: FixtureInferenceRoute,
          display_name: "Claude (subscription)",
          short_name: "Claude"
        )

      [%{selection: selection}] =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )
        |> Enum.filter(
          &(&1.inference_route && &1.inference_route.display_name == "Claude (subscription)")
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :no_subscription, remedy}
        )

      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      conn = %{connection(session) | model_selection: selection}

      assert {:ok, items, meta} = AgentModelSource.async_fetch(context(conn, 1))
      refute Enum.any?(items, &(&1.group == "Claude (subscription)" and model_choice?(&1)))
      assert meta.status =~ "Claude (subscription)"
      assert meta.status =~ remedy
    end

    test "inconclusive and rate-limited contributed routes stay visible and keep reset context",
         %{registry: registry} do
      {:ok, inc_reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :inconclusive_bridge},
          id: "inc_route",
          module: FixtureInferenceRoute,
          display_name: "Claude (subscription)"
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          inc_reporter,
          {:ready, "Claude Code (check inconclusive)"}
        )

      {:ok, limit_reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :limit_bridge},
          id: "limit_route",
          module: FixtureInferenceRoute,
          display_name: "Limited Route"
        )

      limit_remedy = "Your Claude plan limit is reached. It resets at 2030-03-17 12:00 UTC."

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          limit_reporter,
          {:unavailable, :rate_limited, limit_remedy}
        )

      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      assert {:ok, items, meta} = AgentModelSource.async_fetch(context(connection(session), 1))

      inc_row = Enum.find(items, &(&1.group == "Claude (subscription)" and model_choice?(&1)))
      assert inc_row != nil
      assert inc_row.disabled == false
      assert inc_row.description =~ "Claude Code (check inconclusive)"

      limit_row = Enum.find(items, &(&1.group == "Limited Route" and model_choice?(&1)))
      assert limit_row != nil
      assert limit_row.disabled == false

      assert Enum.any?(meta.group_notices, fn n ->
               n.group == "Limited Route" and n.status == "Limit reached" and
                 n.message == limit_remedy
             end)
    end

    test "re-check action on a hidden route stays open instead of closing the picker", %{
      registry: registry
    } do
      remedy =
        "Claude Code is not signed in. Run `claude auth login` in a terminal, then try again."

      {:ok, reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :recheck_bridge},
          id: "recheck_route",
          module: FixtureInferenceRoute,
          display_name: "Claude (subscription)",
          short_name: "Claude",
          setup_action: %{
            label: "Use Claude subscription",
            description: "Sign in with Claude Code."
          }
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :not_signed_in, remedy}
        )

      candidates =
        ModelResolver.candidates(
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: Snapshot.new(%{}, nil),
          models: [],
          inference_routes: registry
        )

      session = start_supervised!({ModelPickerSession, {candidates, registry}})
      conn = connection(session)

      assert {:ok, items, _meta} = AgentModelSource.async_fetch(context(conn, 1))
      row = Enum.find(items, &(&1.id == {:route_setup, "recheck_route"}))
      assert row != nil
      assert row.search_text =~ "Use Claude subscription"

      assert {:stay_open, {:check_route, target, "recheck_route", "Claude"}} =
               AgentModelSource.selection_disposition(row, %{target: conn.target})

      assert target == conn.target
    end

    test "transient failure on an empty-catalog route keeps a searchable Connections re-check entry",
         %{registry: registry} do
      remedy = "Claude Code timed out. Try again."

      defmodule TimeoutEmptyRoute do
        @behaviour MingaAgent.InferenceRoute
        @impl true
        def models(_config), do: []
        @impl true
        def availability(_id, _cred),
          do: {:unavailable, :unreachable, "Claude Code timed out. Try again."}

        @impl true
        def discover(_config, _cred),
          do: {{:unavailable, :unreachable, "Claude Code timed out. Try again."}, []}

        @impl true
        def stream(_req), do: {:error, :unreachable}
        @impl true
        def classify_error(_reason), do: {:provider_error, "Claude Code timed out. Try again."}
      end

      {:ok, reporter} =
        InferenceRouteRegistry.register(registry,
          source: {:extension, :timeout_bridge},
          id: "empty_timeout_route",
          module: TimeoutEmptyRoute,
          display_name: "Claude (subscription)",
          short_name: "Claude",
          config: [models: []],
          setup_action: %{
            label: "Use Claude subscription",
            description: "Sign in with Claude Code."
          }
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :unreachable, remedy}
        )

      assert {:ok, items, _meta} =
               AgentModelSource.async_fetch(%Context{
                 buffers: %Buffers{},
                 editing: VimState.new(),
                 search: %Search{},
                 viewport: Viewport.new(80, 24),
                 capabilities: %{},
                 theme: Theme.get!(:catppuccin_frappe),
                 picker_ui: %{
                   context: %{
                     mode: :home,
                     provider_opts: [
                       model_resolver_opts: [
                         inference_routes: registry,
                         credential_snapshot: Snapshot.new(%{}, nil),
                         models: [],
                         apple_availability_fn: fn -> {:error, :unsupported} end
                       ]
                     ]
                   }
                 }
               })

      row = Enum.find(items, &(&1.id == {:route_setup, "empty_timeout_route"}))
      assert row != nil
      assert row.group == "Connections"
      assert row.status == ItemStatus.new(:error, "Unavailable")
      assert row.description =~ remedy
      assert row.description =~ "Select to re-check."
      assert row.search_text =~ "Use Claude subscription"
    end

    test "empty-catalog gateway without a token preserves its Connect gateway_token setup action",
         %{registry: registry} do
      {:ok, gateway} =
        MingaAgent.ModelGateway.new("corp", base_url: "https://gw.corp.example/v1")

      {:ok, reporter} =
        InferenceRouteRegistry.register(
          registry,
          [
            source: {:bundle, :model_gateways},
            id: "gateway-corp",
            module: FixtureInferenceRoute,
            display_name: "Corp Gateway",
            short_name: "Corp",
            setup_action: %{
              label: "Connect Corp Gateway",
              description: "Enter an API token for Corp Gateway."
            }
          ],
          config: [
            models: [FixtureInferenceRoute.model(display_name: "Corp Model")],
            model_gateway: gateway
          ]
        )

      :ok =
        InferenceRouteRegistry.report_status(
          registry,
          reporter,
          {:unavailable, :not_signed_in, "Missing gateway token."}
        )

      session = start_supervised!({ModelPickerSession, {[], registry}})
      conn = connection(session)

      assert {:ok, items, _meta} = AgentModelSource.async_fetch(context(conn, 1))
      rows = Enum.filter(items, &(&1.id == {:route_setup, "gateway-corp"}))
      assert [row] = rows
      assert row.label == "Connect Corp Gateway"
      assert %{intent: {:connect, {:gateway_token, ^gateway}}} = row.meta
    end
  end

  describe "subscription route setup and plan usage" do
    setup do
      suffix = System.unique_integer([:positive])
      events = :"picker_route_events_#{suffix}"
      start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
      registry = :"picker_setup_routes_#{suffix}"
      start_supervised!({InferenceRouteRegistry, name: registry, events: events})

      routes = [
        {"setup#{suffix}", "Setup Fixture"},
        {"offline#{suffix}", "Offline Setup"}
      ]

      reporters =
        Map.new(routes, fn {id, name} ->
          {:ok, reporter} =
            InferenceRouteRegistry.register(registry,
              source: {:extension, :fixture_bridge},
              id: id,
              module: FixtureInferenceRoute,
              display_name: name,
              setup_action: [
                label: "Use #{name}",
                description: "Sign in with the fixture CLI. Minga never sees your login."
              ]
            )

          {id, reporter}
        end)

      %{
        events: events,
        registry: registry,
        reporters: reporters,
        setup_id: "setup#{suffix}",
        offline_id: "offline#{suffix}"
      }
    end

    defp route_session(ctx) do
      observer = FixtureInferenceRoute.observer_env(self())

      routes_file = %{
        "routes" => %{ctx.setup_id => %{"env" => %{"FIXTURE_OBSERVER" => observer}}}
      }

      :ok = Minga.Events.subscribe(:agent_model_discovery_changed, registry: ctx.events)

      session =
        start_supervised!(
          {Session,
           provider: Native,
           persist?: false,
           hooks_enabled?: false,
           events_registry: ctx.events,
           credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
           provider_opts: [
             mcp_enabled?: false,
             credential_opts: [credentials_reader: fn _path -> {:ok, routes_file} end, env: %{}],
             model_resolver_opts: [
               models: [],
               inference_routes: ctx.registry,
               apple_availability_fn: fn -> {:error, :unsupported} end
             ]
           ]}
        )

      assert {:ok, _, _, _} = Session.discover_available_models(session)
      Map.put(ctx, :session, session)
    end

    defp setup_rows(items), do: Enum.filter(items, &match?({:route_setup, _id}, &1.id))

    test "setup rows show each route's readiness and never ask for a secret", ctx do
      ctx = route_session(ctx)
      %{connection: connection} = Session.editor_snapshot(ctx.session)
      ctx_1 = context(connection, 1)
      items = AgentModelSource.candidates(ctx_1)

      # Discovery found a ready route, so ready setup rows move behind "Connect another provider…",
      # while a signed-out route keeps one searchable entry in Connections.
      assert [offline_conn] = setup_rows(items)
      assert offline_conn.group == "Connections"
      assert offline_conn.status == ItemStatus.new(:error, "Not signed in")
      assert connect_row(items)
      rows = items |> connect_row() |> child_items(ctx_1) |> setup_rows()

      ready = Enum.find(rows, &(&1.label == "Use Setup Fixture"))
      offline = Enum.find(rows, &(&1.label == "Use Offline Setup"))

      # Readiness is the chip; the setup text and the account or remedy stay readable as detail.
      assert ready.status == ItemStatus.new(:ready, "Ready")

      assert ready.description ==
               "Sign in with the fixture CLI. Minga never sees your login. · fixture@example.com"

      assert offline.status == ItemStatus.new(:error, "Unavailable")
      assert offline.description =~ FixtureInferenceRoute.remedy()
      assert ready.meta.intent == {:check_route, ctx.setup_id, "Setup Fixture"}

      assert Enum.all?(rows, &match?({:check_route, _id, _name}, &1.meta.intent))
    end

    @tag :tmp_dir
    test "connecting a configured gateway from the child picker opens masked input", ctx do
      endpoint = "https://work.example.invalid/v1"
      {:ok, gateway} = ModelGateway.new(:work, base_url: endpoint)

      assert :ok =
               ModelGateway.install(ctx.registry, [gateway], config_dir: ctx.tmp_dir, env: %{})

      %{session: session} = route_session(ctx)
      assert :ok = Session.subscribe(session)
      %{connection: connection} = Session.editor_snapshot(session)

      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, id} = editor_state(connection, "Prior Model", scheduler)
      picker_context = context(connection, id)

      rows =
        picker_context
        |> AgentModelSource.candidates()
        |> connect_row()
        |> child_items(picker_context)

      row = Enum.find(rows, &(&1.label == "Connect work"))
      assert row.description =~ endpoint

      state = AgentConnectionSource.on_select(row, state)

      assert_receive {:agent_event, ^session,
                      {:connection_changed, %{operation: {:connecting, ref}}}} = change

      assert_receive {:agent_event, ^session, {:connection_input_requested, ^id, _, ^ref, _}} =
                       input

      assert {:noreply, state} = MingaEditor.handle_info(change, state)
      assert {:noreply, state} = MingaEditor.handle_info(input, state)
      state = PromptUI.insert_text(state, "dummy")
      assert {:prompt, %{prompt_ui: prompt}} = state.shell_runtime.state.modal
      assert {label, "•••••", 5} = PromptState.render_data(prompt)
      assert label =~ endpoint
    end

    test "selecting a setup row checks the route on the effect worker and reports the result",
         ctx do
      ctx = route_session(ctx)
      %{connection: connection} = Session.editor_snapshot(ctx.session)
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, workspace_id} = editor_state(connection, "Prior Model", scheduler)

      picker_context = context(connection, workspace_id)
      items = AgentModelSource.candidates(picker_context)

      [row | _rest] =
        items
        |> connect_row()
        |> child_items(picker_context)
        |> setup_rows()
        |> Enum.filter(&(&1.label == "Use Setup Fixture"))

      assert_receive {:fixture_availability_checked, _id, _discovery_caller}

      state = AgentConnectionSource.on_select(row, state)
      assert state.shell_runtime.state.notice.message == "Checking Setup Fixture…"

      setup_id = ctx.setup_id
      assert_receive {:fixture_availability_checked, ^setup_id, caller}
      assert caller not in [self(), ctx.session]

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{value: {:completed, {:notice, message}}} = outcome}

      assert message == "Setup Fixture is ready: fixture@example.com."

      assert {:noreply, state} =
               MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

      assert state.shell_runtime.state.notice.message == message
      assert state.workspace.agent_ui.panel.model_name == "Prior Model"
    end

    test "a plan limit adds a notification whose action opens the model picker", ctx do
      ctx = route_session(ctx)
      %{connection: connection} = Session.editor_snapshot(ctx.session)
      {state, _workspace_id} = editor_state(connection, "Prior Model", nil)
      message = "Setup Fixture plan limit reached. Resets at 3:40 PM. Switch model to continue."

      state =
        MingaEditor.Agent.Events.dispatch(state, ctx.session, {:model_limit_reached, message})

      assert [notification] =
               Enum.filter(state.feedback.notifications.items, &(&1.id == "agent:model_limit"))

      assert notification.body == message

      assert [%{id: "choose_model", label: "Choose another model", dispatch: action}] =
               notification.actions

      assert action == {:command, :agent_pick_model}

      # The action runs the same command the GUI dispatches; the draft must survive it.
      ui =
        state.workspace.agent_ui
        |> MingaEditor.Agent.PromptBuffer.ensure()
        |> MingaEditor.Agent.PromptBuffer.insert_char("keep my draft")

      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) ==
               "keep my draft"

      opened = MingaEditor.Commands.execute(state, :agent_pick_model)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(opened.workspace.agent_ui) ==
               "keep my draft"

      assert {:picker, %{picker_ui: %{source: AgentModelSource}}} =
               opened.shell_runtime.state.modal

      assert {:ok, %Minga.Command{}} =
               Minga.Command.Registry.lookup(Minga.Command.Registry, :agent_pick_model)
    end

    test "an unchecked route still badges known plan warnings and limit refusals until they clear",
         ctx do
      reporter = ctx.reporters[ctx.setup_id]
      resets_at = DateTime.add(DateTime.utc_now(), 3_600)
      week = %{kind: "seven_day", utilization: 0.31, resets_at: nil, status: :allowed}
      busy = %{kind: "five_hour", utilization: 0.82, resets_at: resets_at, status: :warning}

      for {windows, badge} <- [
            {[], nil},
            {[busy, week], ItemStatus.new(:warn, "Near limit · 82%")},
            {[%{busy | status: :rejected}, week], ItemStatus.new(:error, "Limit reached")},
            {[], nil}
          ] do
        :ok = InferenceRouteRegistry.report_usage(ctx.registry, reporter, windows)
        row = route_items(ctx.registry)["Setup Fixture"]
        assert row.status == badge
        assert row.description =~ "Not checked"
        refute row.description =~ "7d"

        if badge do
          assert row.description =~
                   ~r/^Not checked · 5h limit resets (\w{3} )?\d{1,2}:\d{2} (AM|PM) · /
        else
          refute row.description =~ "limit"
        end
      end
    end

    test "only near or reached plan limits get a badge", ctx do
      reporter = ctx.reporters[ctx.setup_id]

      {:ok, _reporter} =
        InferenceRouteRegistry.register(
          ctx.registry,
          [
            source: {:extension, :fixture_bridge},
            id: "metered#{ctx.setup_id}",
            module: FixtureInferenceRoute,
            display_name: "Metered Fixture"
          ],
          config: [models: [FixtureInferenceRoute.model(id: "metered-model", cost: :metered)]]
        )

      InferenceRouteRegistry.refresh_availability(ctx.registry)
      :ok = InferenceRouteRegistry.report_status(ctx.registry, reporter, {:ready, "Claude Max"})
      resets_at = DateTime.add(DateTime.utc_now(), 3_600)

      window = fn utilization, status ->
        %{kind: "five_hour", utilization: utilization, resets_at: resets_at, status: status}
      end

      rows = route_items(ctx.registry)
      assert rows["Setup Fixture"].status == nil
      assert rows["Setup Fixture"].columns == {"", "200k ctx", "thinking off"}

      assert rows["Setup Fixture"].description =~ ~r/^Claude Max · checking plan usage/

      assert rows["Metered Fixture"].status == nil
      refute rows["Metered Fixture"].description =~ "plan usage"
      assert rows["Offline Setup"] == nil

      cases = [
        {[window.(0.45, :allowed)], nil, "45% used"},
        {[window.(0.79, :allowed)], nil, "79% used"},
        {[window.(0.82, :warning)], ItemStatus.new(:warn, "Near limit · 82%"), nil},
        {[window.(1.0, :warning)], ItemStatus.new(:error, "Limit reached"), nil},
        {[window.(0.6, :rejected)], ItemStatus.new(:error, "Limit reached"), nil},
        {[], nil, nil}
      ]

      for {windows, badge, usage_detail} <- cases do
        :ok = InferenceRouteRegistry.report_usage(ctx.registry, reporter, windows)
        row = route_items(ctx.registry)["Setup Fixture"]
        assert row.status == badge, "#{inspect(windows)} gave #{inspect(row.status)}"

        if usage_detail do
          assert row.description =~ usage_detail
        else
          refute row.description =~ "%"
        end

        refute row.description =~ "Ready"
        refute row.description =~ "subscription"
        assert row.description =~ ~r/^Claude Max/
        assert windows == [] != (row.description =~ ~r/5h limit resets (\w{3} )?\d{1,2}:\d{2}/)
      end
    end

    test "a plan window whose reset has passed no longer reads as the limit", ctx do
      reporter = ctx.reporters[ctx.setup_id]
      InferenceRouteRegistry.refresh_availability(ctx.registry)
      :ok = InferenceRouteRegistry.report_status(ctx.registry, reporter, {:ready, "Claude Max"})
      passed = DateTime.add(DateTime.utc_now(), -60)
      later = DateTime.add(DateTime.utc_now(), 3 * 86_400)

      expired = fn utilization, status ->
        %{kind: "five_hour", utilization: utilization, resets_at: passed, status: status}
      end

      week = %{kind: "seven_day", utilization: 0.31, resets_at: later, status: :allowed}

      cases = [
        [expired.(1.0, :rejected)],
        [expired.(1.0, :warning)],
        [expired.(1.0, :rejected), week]
      ]

      for windows <- cases do
        :ok = InferenceRouteRegistry.report_usage(ctx.registry, reporter, windows)
        row = route_items(ctx.registry)["Setup Fixture"]
        assert row.status == nil
        # The passed reset is never shown; a window still in force keeps its own reset.
        refute row.description =~ "5h"
        assert match?([_, _], windows) == (row.description =~ ~r/7d limit resets \w{3} /)
      end
    end

    test "a ready subscription route says it is checking plan usage until its first report",
         ctx do
      {:ok, _reporter} =
        InferenceRouteRegistry.register(
          ctx.registry,
          [
            source: {:extension, :fixture_bridge},
            id: "metered#{ctx.setup_id}",
            module: FixtureInferenceRoute,
            display_name: "Metered Fixture"
          ],
          config: [models: [FixtureInferenceRoute.model(id: "metered-model", cost: :metered)]]
        )

      :ok =
        InferenceRouteRegistry.report_status(
          ctx.registry,
          ctx.reporters[ctx.setup_id],
          {:ready, "me"}
        )

      rows = route_items(ctx.registry)

      # Usage follows readiness; the metered and the unavailable routes have no plan to wait for.
      assert rows["Setup Fixture"].status == nil
      assert rows["Setup Fixture"].description =~ ~r/^me · checking plan usage/
      refute rows["Offline Setup"].description =~ "checking plan usage"
      refute rows["Metered Fixture"].description =~ "checking"

      :ok = InferenceRouteRegistry.report_usage(ctx.registry, ctx.reporters[ctx.setup_id], [])

      rows = route_items(ctx.registry)
      assert rows["Setup Fixture"].status == nil
      refute rows["Setup Fixture"].description =~ "checking"
      refute rows["Setup Fixture"].description =~ "limit"
    end

    test "an open chooser lists usage as soon as a route reports it and keeps query and selection",
         ctx do
      :ok = Minga.Events.subscribe(:inference_route_status_changed, registry: ctx.events)
      ctx = route_session(ctx)
      %{connection: connection} = Session.editor_snapshot(ctx.session)
      task_supervisor = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
      :ok = EffectScheduler.attach(scheduler, self())
      {state, _workspace_id} = editor_state(connection, "Prior Model", scheduler)
      assert {:ok, state} = SlashCommand.execute(state, "/model")

      assert {:ok, state} = land_fetch(state, scheduler)
      setup_id = ctx.setup_id
      assert_receive {:fixture_availability_checked, ^setup_id, _worker}
      refute_received {:fixture_availability_checked, ^setup_id, _other_worker}
      assert row_item(state, "Setup Fixture").description =~ "checking plan usage"

      state =
        PickerUI.update_picker(state, fn ps ->
          filtered = Picker.filter(ps.picker, "fixture")
          model = Enum.find(filtered.filtered, &(&1.group == "Setup Fixture"))
          PickerState.update_picker(ps, Picker.select_id(filtered, model.id))
        end)

      selected = Picker.selected_id(picker_ui(state).picker)

      :ok =
        InferenceRouteRegistry.report_usage(ctx.registry, ctx.reporters[setup_id], [
          %{kind: "five_hour", utilization: 0.45, resets_at: nil, status: :allowed}
        ])

      assert_receive {:minga_event, :inference_route_status_changed,
                      %StatusChangedEvent{status: %Status{plan_usage: [_window]}}} = usage_event

      await_snapshot(ctx.session, fn models, _notice ->
        Enum.any?(models, fn model ->
          match?(%{status: %Status{plan_usage: [%{utilization: 0.45}]}}, model.inference_route)
        end)
      end)

      assert {:noreply, state} = MingaEditor.handle_info(usage_event, state)
      assert {:ok, state} = land_fetch(state, scheduler)
      refute_received {:fixture_availability_checked, _id, _caller}

      row = row_item(state, "Setup Fixture")
      assert row.status == nil
      assert row.description =~ "fixture@example.com · 5h limit · 45% used ·"

      assert picker_ui(state).picker.query == "fixture"
      assert Picker.selected_id(picker_ui(state).picker) == selected
    end
  end

  # Model rows by route display name (the row's group), from a session that lists the registry's current routes.
  defp route_items(registry) do
    opts = [
      backend_spec: MingaAgent.ProviderPacks.Native.spec(),
      credential_snapshot: Snapshot.new(%{}, nil),
      models: [],
      inference_routes: registry
    ]

    session =
      start_supervised!({ModelPickerSession, ModelResolver.candidates(opts)},
        id: make_ref()
      )

    context(connection(session), 1)
    |> model_items()
    |> Map.new(fn item -> {item.group, item} end)
  end

  defp land_fetch(state, scheduler) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, {:ok, _items, _candidates, _meta}}} = fetched}

    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, fetched}, state)
    {:ok, state}
  end

  defp picker_ui(state) do
    {:picker, %{picker_ui: picker_ui}} = state.shell_runtime.state.modal
    picker_ui
  end

  defp row_item(state, route_name) do
    Enum.find(
      picker_ui(state).picker.items,
      &(model_choice?(&1) and &1.group == route_name)
    )
  end

  defp start_codex_session(plug, events, path \\ "/tmp/model-picker-oauth.json") do
    credential = OAuth.new("picker-account", path)
    snapshot = Snapshot.new(%{"openai" => :env}, credential)

    oauth = fn :openai_codex, oauth_file: path ->
      {:ok,
       %{
         provider_key: "openai-codex",
         account_id: credential.account_id,
         oauth_file: path,
         token: "picker-token"
       }}
    end

    start_supervised!(
      {Session,
       provider: Native,
       credentials_snapshot_fn: fn -> snapshot end,
       model: "openai:no-such-model",
       persist?: false,
       events_registry: events,
       hooks_enabled?: false,
       provider_opts: [
         mcp_enabled?: false,
         model_resolver_opts:
           Keyword.merge(ModelSelectionFixture.resolver_opts(),
             inference_routes: private_routes(),
             apple_availability_fn: fn -> {:error, :unsupported} end
           ),
         credential_opts: [
           oauth_path: path,
           oauth_resolver: oauth,
           plug: plug
         ]
       ]}
    )
  end

  test "partial rows and connection actions open while Codex is slow, then update by identity" do
    owner = self()
    events = discovery_events()

    session =
      start_codex_session(
        fn conn ->
          send(owner, {:codex_probe, self()})

          receive do
            :reply ->
              Req.Test.json(conn, %{
                "models" => [%{"slug" => "test-model", "visibility" => "list"}]
              })
          end
        end,
        events
      )

    assert_receive {:codex_probe, worker}

    await_snapshot(session, fn models, _notice ->
      Enum.any?(models, &(&1.selection.route.request_provider == :openai))
    end)

    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    {state, _workspace_id} = editor_state(connection(session), "Prior Model", scheduler)

    assert {:ok, opened} = SlashCommand.execute(state, "/model")
    assert {:ok, opened} = land_fetch(opened, scheduler)
    assert [api] = Enum.filter(picker_ui(opened).picker.items, &model_choice?/1)
    assert request_provider(api) == :openai
    assert connect_row(picker_ui(opened).picker.items)
    assert [completion] = SlashCommand.completion_candidates(opened, "model test")
    assert completion.insert == "model #{api.id}"

    opened =
      PickerUI.update_picker(opened, fn ps ->
        picker = Picker.filter(ps.picker, "test")
        PickerState.update_picker(ps, Picker.select_id(picker, api.id))
      end)

    # Another conversation's inventory doesn't touch this chooser.
    assert {:noreply, ^opened} = MingaEditor.handle_info(discovery_event(self()), opened)

    # Start a relist and hold the formatted result until a newer snapshot is published.
    opened = AgentModelSource.route_status_changed(opened)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, {:ok, _, _, _}}} = obsolete}

    send(worker, :reply)

    await_snapshot(session, fn models, _notice ->
      Enum.any?(models, &(&1.selection.route.request_provider == :openai_codex))
    end)

    assert {:noreply, opened} = MingaEditor.handle_info(discovery_event(session), opened)

    assert {:noreply, opened} =
             MingaEditor.handle_info({:effect_result, scheduler, obsolete}, opened)

    assert Picker.selected_id(picker_ui(opened).picker) == api.id
    assert {:ok, opened} = land_fetch(opened, scheduler)

    providers =
      for item <- picker_ui(opened).picker.items, model_choice?(item), do: request_provider(item)

    assert Enum.sort(providers) == [:openai, :openai_codex]
    assert picker_ui(opened).picker.query == "test"
    assert Picker.selected_id(picker_ui(opened).picker) == api.id
    assert [_, _] = SlashCommand.completion_candidates(opened, "model test")

    # Reopening consumes the same prepared rows, without another provider request.
    assert {:ok, reopened} = SlashCommand.execute(PickerUI.cancel(opened), "/model")
    assert {:ok, reopened} = land_fetch(reopened, scheduler)

    assert Enum.filter(picker_ui(reopened).picker.items, &model_choice?/1) ==
             Enum.filter(picker_ui(opened).picker.items, &model_choice?/1)

    refute_receive {:codex_probe, _}, 50
  end

  test "Codex discovery failure keeps API-key choices and shows a login notice" do
    events = discovery_events()
    session = start_codex_session(fn conn -> Plug.Conn.send_resp(conn, 401, "") end, events)
    await_snapshot(session, fn _models, notice -> is_binary(notice) and notice =~ "/login" end)

    ctx = context(connection(session), 1)
    assert {:ok, items, %{status: status}} = AgentModelSource.async_fetch(ctx)
    assert [item] = Enum.filter(items, &model_choice?/1)
    assert request_provider(item) == :openai
    assert status =~ "/login"
    assert connect_row(items)
    labels = items |> connect_row() |> child_items(ctx) |> Enum.map(& &1.label)
    assert "Sign in with ChatGPT" in labels
    refute "Connect openai with API key" in labels
  end

  test "superseded snapshots drop even API-key model rows, but keep connection actions" do
    [api | _] = connected_candidates()
    session = start_supervised!({ModelPickerSession, [api]})
    ctx = context(connection(session), 1)
    items = AgentModelSource.candidates(ctx)
    validity = :atomics.new(1, [])

    assert {:ok, projected, candidates, %{}} =
             AgentModelSource.for_publication(
               {:ok, items, Candidate.from_items(items), %{model_discovery: {session, validity}}},
               session
             )

    assert projected == [connect_row(items)]
    assert Enum.map(candidates, & &1.item) == projected
  end

  test "an authoritative remote revision rejects older and unversioned worker rows" do
    [api | _] = connected_candidates()
    session = start_supervised!({ModelPickerSession, [api]})
    items = AgentModelSource.candidates(context(connection(session), 1))
    connections = [connect_row(items)]
    previous = Picker.new(connections)
    candidates = Candidate.from_items(items)

    for revision <- [nil, 1] do
      assert {:ok, ^connections, _, %{}} =
               AgentModelSource.for_publication(
                 {:ok, items, candidates, %{remote_model_revision: {session, revision}}},
                 session,
                 previous,
                 2
               )
    end

    current = {:ok, items, candidates, %{remote_model_revision: {session, 2}}}
    assert AgentModelSource.for_publication(current, session, previous, 2) == current
  end

  test "revoking an API key removes its visible row before the relist lands" do
    events = discovery_events()
    configured = :atomics.new(1, [])
    :atomics.put(configured, 1, 1)

    session =
      start_supervised!(
        {Session,
         provider: Native,
         persist?: false,
         hooks_enabled?: false,
         model: "openai:no-such-model",
         events_registry: events,
         credentials_snapshot_fn: fn ->
           keys = if :atomics.get(configured, 1) == 1, do: %{"openai" => :env}, else: %{}
           Snapshot.new(keys, nil)
         end,
         provider_opts: [
           mcp_enabled?: false,
           model_resolver_opts:
             Keyword.merge(ModelSelectionFixture.resolver_opts(),
               inference_routes: private_routes(),
               apple_availability_fn: fn -> {:error, :unsupported} end
             )
         ]}
      )

    await_snapshot(session, fn models, _notice ->
      Enum.any?(models, &(&1.selection.route.request_provider == :openai))
    end)

    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    {state, _workspace_id} = editor_state(connection(session), "Prior Model", scheduler)
    assert {:ok, opened} = SlashCommand.execute(state, "/model")
    assert {:ok, opened} = land_fetch(opened, scheduler)
    assert Enum.any?(picker_ui(opened).picker.items, &model_choice?/1)

    remote_supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())

    remote_scheduler =
      start_supervised!({EffectScheduler, task_supervisor: remote_supervisor}, id: make_ref())

    :ok = EffectScheduler.attach(remote_scheduler, self())
    {remote, id} = editor_state(connection(session), "Prior Model", remote_scheduler)

    driver = %MingaEditor.Remote.SessionClient.Attachment{
      pid: self(),
      id: id,
      session: session,
      capability: make_ref()
    }

    remote =
      Conversations.update(remote, id, fn conversation ->
        conversation
        |> Conversation.set_remote_session(
          MingaEditor.State.Conversation.RemoteSession.new("loopback", id, :connected)
        )
        |> Conversation.set_remote_driver(driver)
      end)

    assert {:ok, remote} = SlashCommand.execute(remote, "/model")
    assert {:ok, remote} = land_fetch(remote, remote_scheduler)
    assert Enum.any?(picker_ui(remote).picker.items, &model_choice?/1)

    # Capture a result that was produced on the authoritative node before revocation.
    remote = PickerUI.refresh_items(remote)

    assert_receive {:effect_result, ^remote_scheduler,
                    %Outcome{value: {:completed, {:ok, _, _, _}}} = obsolete}

    :atomics.put(configured, 1, 0)
    Session.refresh_credentials(session)
    await_snapshot(session, fn models, _notice -> models == [] end)

    assert {:noreply, opened} = MingaEditor.handle_info(discovery_event(session), opened)
    refute Enum.any?(picker_ui(opened).picker.items, &model_choice?/1)
    assert {:ok, opened} = land_fetch(opened, scheduler)
    assert Enum.any?(picker_ui(opened).picker.items, &(&1.label == "Retry current connection"))

    assert {:ok, [], _, revision} = Session.remote_cached_available_models(session)
    event = {:remote_agent_event, self(), session, {:model_discovery_updated, revision, []}}
    assert {:noreply, remote} = MingaEditor.handle_info(event, remote)
    refute Enum.any?(picker_ui(remote).picker.items, &model_choice?/1)

    assert {:noreply, remote} =
             MingaEditor.handle_info({:effect_result, remote_scheduler, obsolete}, remote)

    refute Enum.any?(picker_ui(remote).picker.items, &model_choice?/1)
    assert {:ok, remote} = land_fetch(remote, remote_scheduler)
    refute Enum.any?(picker_ui(remote).picker.items, &model_choice?/1)
  end

  # Hold only this test's registry at the rebuild worker's first read, after the mutation reply.
  defp with_held_discovery_rebuild(registry, mutate, assert_gap) do
    gate = make_ref()
    :ok = :sys.install(registry, {gate, &hold_discovery_guards/3, {self(), gate}})

    try do
      assert :ok = mutate.()
      assert_receive {:rebuild_held, ^gate}
      assert_gap.()
    after
      send(Process.whereis(registry), {:release_rebuild, gate})
      :ok = :sys.remove(registry, gate)
    end
  end

  defp hold_discovery_guards({parent, gate}, {:in, {:"$gen_call", _, :discovery_guards}}, _) do
    send(parent, {:rebuild_held, gate})

    receive do
      {:release_rebuild, ^gate} -> :done
    end
  end

  defp hold_discovery_guards(state, _event, _registry), do: state

  defp private_routes do
    registry = :"picker_empty_routes_#{System.unique_integer([:positive])}"
    start_supervised!({InferenceRouteRegistry, name: registry}, id: registry)
    registry
  end

  defp discovery_events do
    events = :"picker_discovery_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events}, id: events)
    :ok = Minga.Events.subscribe(:agent_model_discovery_changed, registry: events)
    events
  end

  defp discovery_event(session),
    do: {:minga_event, :agent_model_discovery_changed, %{session: session}}

  defp await_snapshot(session, predicate) do
    case Session.cached_available_models(session) do
      {:ok, models, notice, _validity} ->
        if predicate.(models, notice), do: :ok, else: await_discovery_event(session, predicate)

      :unavailable ->
        await_discovery_event(session, predicate)
    end
  end

  defp await_discovery_event(session, predicate) do
    assert_receive {:minga_event, :agent_model_discovery_changed, %{session: ^session}}
    await_snapshot(session, predicate)
  end

  test "keeps duplicate display names distinct by exact route identity" do
    first =
      ModelSelectionFixture.selection(
        model_id: "shared-name",
        display_name: "Shared Model",
        route_id: "openai/shared-name"
      )

    second =
      ModelSelectionFixture.selection(
        model_id: "shared-name-v2",
        display_name: "Shared Model",
        route_id: "openai/shared-name-v2"
      )

    candidates = [
      %ModelCandidate{selection: first, favorite: false, current: true},
      %ModelCandidate{selection: second, favorite: false, current: false}
    ]

    session = start_supervised!({ModelPickerSession, candidates})
    items = model_items(context(connection(session), 1))

    assert Enum.map(items, & &1.label) == ["Shared Model", "Shared Model"]
    assert items |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 2
    assert Enum.all?(items, &String.contains?(&1.search_text, "api.openai.example"))
  end

  defmodule RecordingSession do
    use GenServer

    @spec start_link({[ModelCandidate.t()], pid()}) :: GenServer.on_start()
    def start_link(fixture), do: GenServer.start_link(__MODULE__, fixture)

    @impl GenServer
    def init(fixture), do: {:ok, fixture}

    @impl GenServer
    def handle_call(:inference_route_context, _from, fixture),
      do: {:reply, {:error, :unsupported}, fixture}

    def handle_call(:get_available_models, _from, {candidates, _test} = fixture),
      do: {:reply, {:ok, candidates}, fixture}

    def handle_call(
          {:set_model_for_target, _target, _selection, _level} = call,
          _from,
          {_c, test} = fixture
        ) do
      send(test, {:session_call, call})
      {:reply, :ok, fixture}
    end
  end

  test "choosing a model opens its thinking levels, and choosing a level sets the model and the level together" do
    selection =
      ModelSelectionFixture.selection(
        model_provider: "anthropic",
        model_id: "claude-sonnet-5",
        display_name: "Claude Sonnet 5",
        reasoning: %{effort: "medium", options: ["off", "low", "medium", "high"]}
      )

    fixed =
      ModelSelectionFixture.selection(
        model_id: "fixed-model",
        display_name: "Fixed",
        reasoning: %{effort: "high", options: ["high"]}
      )

    candidates = [
      %ModelCandidate{selection: selection, favorite: false, current: true},
      %ModelCandidate{selection: fixed, favorite: false, current: false}
    ]

    session = start_supervised!({RecordingSession, {candidates, self()}})
    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    connection = connection(session)
    {state, workspace_id} = editor_state(connection, "Claude Sonnet 5", scheduler)
    ctx = context(connection, workspace_id)
    [sonnet, fixed_row] = model_items(ctx)

    # A model with one level switches at once; a model with several opens them.
    assert elem(fixed_row.columns, 2) == "thinking fixed"
    assert AgentModelSource.selection_disposition(fixed_row, ctx.picker_ui.context) == :accept

    assert {:stay_open, {:nested, AgentModelLevelSource, child}} =
             AgentModelSource.selection_disposition(sonnet, ctx.picker_ui.context)

    levels = AgentModelLevelSource.candidates(%{ctx | picker_ui: %{context: child}})
    assert Enum.map(levels, & &1.label) == ["Off", "Low", "Medium", "High"]
    assert Enum.all?(levels, &(&1.group == "Thinking · Claude Sonnet 5 on OpenAI API"))
    assert [%{label: "Medium"}] = Enum.filter(levels, & &1.active)

    high = Enum.find(levels, &(&1.id == "high"))
    _state = AgentModelLevelSource.on_select(high, state)

    assert_receive {:session_call, {:set_model_for_target, target, ^selection, "high"}}
    assert target == connection.target
  end

  test "rejected picker selection preserves the prior visible model" do
    selection = ModelSelectionFixture.selection(display_name: "Rejected Model")
    candidate = %ModelCandidate{selection: selection, favorite: false, current: false}
    message = "The exact credential profile is unavailable. Pick another route."
    session = start_supervised!({RejectingSession, {[candidate], message}})
    task_supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    connection = connection(session)
    {state, workspace_id} = editor_state(connection, "Prior Model", scheduler)
    [item] = model_items(context(connection, workspace_id))

    state = AgentModelSource.on_select(item, state)
    assert_receive {:effect_result, ^scheduler, %Outcome{} = outcome}

    assert {:noreply, state} =
             MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)

    assert state.workspace.agent_ui.panel.model_name == "Prior Model"
    assert state.shell_runtime.state.notice.message == message
  end

  test "a delayed save for the same durable ID cannot notify a replacement conversation" do
    session = start_supervised!({ModelPickerSession, []})
    committed = connection(session)
    {state, id} = editor_state(committed, "Active Model", nil)

    replacement_session = start_supervised!({ModelPickerSession, []}, id: :replacement)
    replacement = connection(replacement_session)
    assert replacement.target.session_id == committed.target.session_id
    {replaced, ^id} = editor_state(replacement, "Restored Model", nil)

    for {event, message} <- [
          {:connection_api_key_saved, "API key saved."},
          {:connection_gateway_saved, "Gateway connected. Reopen /model to choose a model."}
        ] do
      saved = {:agent_event, session, {event, id, committed.target, make_ref()}}
      assert {:noreply, notified} = MingaEditor.handle_info(saved, state)
      assert notified.shell_runtime.state.notice.message == message

      assert {:noreply, ignored} = MingaEditor.handle_info(saved, replaced)
      refute ignored.shell_runtime.state.notice.message
    end
  end

  test "a delayed authorization link failure cannot notify a replacement sign-in" do
    session = start_supervised!({ModelPickerSession, []})
    original = connection(session)
    first = make_ref()
    next = make_ref()
    {state, id} = editor_state(%{original | operation: {:connecting, first}}, "Active Model", nil)
    url = "https://auth.openai.com/oauth/authorize?fixture=1"
    ready = MingaAgent.OAuth.ManualReady.new(original.target, first, self(), "first", url)
    state = ConnectionSetup.offer_oauth(state, ready)
    prompt = state.workspace.agent_ui.connection_prompt

    effect = %ConnectionSetup{
      target: original.target,
      intent: {:authorization_url, :open, prompt}
    }

    request = Request.new(effect, {:connection_authorization, session}, Policy.fifo(0))
    failed = Outcome.failed(request, :authorization_link_unavailable)
    {notified, _} = ConnectionSetup.apply(state, failed)
    assert notified.shell_runtime.state.notice.message =~ "Could not open or copy"

    {replacement, ^id} =
      editor_state(%{original | operation: {:connecting, next}}, "Active Model", nil)

    ready = MingaAgent.OAuth.ManualReady.new(original.target, next, self(), "next", url)
    replacement = ConnectionSetup.offer_oauth(replacement, ready)
    {ignored, _} = ConnectionSetup.apply(replacement, failed)
    assert ignored.shell_runtime.state.notice == replacement.shell_runtime.state.notice
    assert ignored.workspace.agent_ui.connection_prompt.operation_ref == next
  end

  test "an inactive result reaches only its captured target, while retries and model results from a replaced attachment are stale" do
    session_a = start_supervised!({ModelPickerSession, []}, id: :model_a)
    session_b = start_supervised!({ModelPickerSession, []}, id: :model_b)
    connection_a = connection(session_a)
    connection_b = connection(session_b, "other-conversation")
    {focused_a, id_a} = editor_state(connection_a, "A", nil)
    {focused_b, id_b} = editor_state(connection_b, "B", nil)
    assert {:ok, entry_a} = Conversations.fetch(focused_a, id_a)
    focused_b = Conversations.open(focused_b, entry_a)
    assert {:ok, ^id_b, ^connection_b} = ConnectionAction.origin(focused_b)

    retry = %ConnectionAction{target: connection_a.target, intent: :retry}
    request = Request.new(retry, {:agent_connection, session_a}, Policy.fifo(0))
    failed = Outcome.failed(request, :session_unavailable)
    {updated, ^failed} = ConnectionAction.apply(focused_b, failed)

    assert {:ok,
            %{
              ui: %{
                toast: %{
                  message: "The original agent session is unavailable. Reconnect before retrying."
                }
              }
            }} =
             Conversations.fetch(updated, id_a)

    assert {:ok, %{ui: %{toast: nil}}} = Conversations.fetch(updated, id_b)
    assert updated.workspace.agent_ui == focused_b.workspace.agent_ui
    assert updated.shell_runtime.state.notice == focused_b.shell_runtime.state.notice

    model = %ConnectionAction{target: connection_a.target, intent: {:model, "test/model"}}
    request = Request.new(model, {:agent_connection, session_a}, Policy.fifo(0))
    result = Outcome.failed(request, :stale_target)
    replacement = start_supervised!({ModelPickerSession, []}, id: :model_a_replacement)
    {new_a, ^id_a} = editor_state(connection(replacement), "New A", nil)

    before_snapshot =
      Conversations.update(
        focused_a,
        id_a,
        &Conversation.refresh_session_pid(&1, session_a, replacement)
      )

    for state <- [new_a, before_snapshot, Conversations.close(focused_b, id_a)] do
      assert {^state, %Outcome{value: {:stale, :connection_origin_removed}}} =
               ConnectionAction.apply(state, result)
    end
  end

  test "moving focus to another conversation drops sensitive input without moving the offered request" do
    session_a = start_supervised!({ModelPickerSession, []}, id: :credential_a)
    session_b = start_supervised!({ModelPickerSession, []}, id: :credential_b)
    ref = make_ref()
    connection_a = %{connection(session_a) | operation: {:connecting, ref}}
    connection_b = connection(session_b, "credential-conversation-b")
    {state, id_a} = editor_state(connection_a, "A", nil)
    {focused_b, id_b} = editor_state(connection_b, "B", nil)
    assert {:ok, entry_b} = Conversations.fetch(focused_b, id_b)
    state = Conversations.open(state, entry_b)
    offered = ConnectionSetup.offer(state, connection_a.target, ref, {:api_key, "openai"})
    assert {:prompt, %{prompt_ui: %{sensitive: true}}} = offered.shell_runtime.state.modal

    # Use the production split/focus path to dispose of the old sensitive modal.
    moved = Conversations.open_in_split(offered, id_b)
    assert moved.shell_runtime.state.modal == :none

    assert {:ok, %{ui: %{connection_prompt: %{operation_ref: ^ref}}}} =
             Conversations.fetch(moved, id_a)

    assert {:ok, %{ui: %{connection_prompt: nil}}} = Conversations.fetch(moved, id_b)

    assert ConnectionSetup.offer(moved, connection_a.target, ref, {:api_key, "openai"}).shell_runtime.state.modal ==
             :none
  end

  test "home mode coalesces :loading route and discovery refreshes and ignores unrelated session updates" do
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    base =
      MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
      |> then(&%{&1 | effect_scheduler: scheduler})
      |> EditorState.enter_empty_state()

    loading_state = AgentModelSource.open_home(base)

    assert {:picker, %{picker_ui: %{load_status: :loading}}} =
             loading_state.shell_runtime.state.modal

    # While :loading, route_status_changed and shared_discovery_changed mark pending refresh without restarting fetch.
    marked = AgentModelSource.route_status_changed(loading_state)

    assert {:picker, %{picker_ui: %{load_status: :loading, context: %{rows: :route_changed}}}} =
             marked.shell_runtime.state.modal

    shared_marked = AgentModelSource.shared_discovery_changed(loading_state)

    assert {:picker, %{picker_ui: %{load_status: :loading, context: %{rows: :route_changed}}}} =
             shared_marked.shell_runtime.state.modal

    # When that in-flight fetch delivers its pre-update result, relist_after_fetch schedules a fresh fetch.
    assert {:ok, relisted} = land_fetch(shared_marked, scheduler)

    assert {:picker, %{picker_ui: %{load_status: :loading, context: %{rows: :current}}}} =
             relisted.shell_runtime.state.modal

    assert {:ok, settled} = land_fetch(relisted, scheduler)

    assert {:picker, %{picker_ui: %{load_status: :ready, context: %{rows: :current}}}} =
             settled.shell_runtime.state.modal

    # Settle to :loaded, then confirm an unrelated background session pid is ignored.
    settled_state =
      PickerUI.update_picker(loading_state, &%{&1 | load_status: :loaded})

    unrelated_session = spawn(fn -> :ok end)
    assert AgentModelSource.discovery_changed(settled_state, unrelated_session) == settled_state
  end

  defp editor_state(
         %ConnectionSnapshot{target: %{session: session, session_id: id}} = connection,
         model_name,
         scheduler
       ) do
    viewport = Viewport.new(80, 24)
    chat = Window.new_agent_chat(1, id, viewport, nil)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => chat})

    agent_ui =
      UIState.new()
      |> UIState.project_connection(connection)
      |> UIState.set_model_name(model_name)

    state =
      %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: nil, rendering: :disabled},
        workspace: %MingaEditor.Session.State{
          editing: VimState.new(),
          agent_ui: agent_ui,
          windows: windows,
          keymap_scope: :agent
        },
        effect_scheduler: scheduler
      }
      |> Conversations.open(Conversation.attach(Conversation.new(id, agent_ui), session))
      |> Conversations.remember(id)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_state(%AgentState{
        runtime: %RuntimeState{status: :idle},
        error: nil,
        spinner_timer: nil
      })

    {state, id}
  end

  defp context(%ConnectionSnapshot{target: %{session: session} = target} = snapshot, _id) do
    %Context{
      buffers: %Buffers{},
      editing: VimState.new(),
      search: %Search{},
      viewport: Viewport.new(80, 24),
      agent_session: session,
      picker_ui: %{
        context: %{
          target: target,
          connection: snapshot,
          connection_prompt: nil
        }
      },
      capabilities: %{},
      theme: Theme.get!(:catppuccin_frappe)
    }
  end

  defp connect_row(items),
    do: Enum.find(items, &(&1.id == {:connection, :connect_another_provider}))

  # The rows of the child picker that a "Connect another provider…" row opens.
  defp child_items(item, %Context{picker_ui: %{context: origin}} = ctx) do
    assert {:stay_open, {:nested, AgentConnectionSource, child}} =
             AgentModelSource.selection_disposition(item, origin)

    AgentConnectionSource.candidates(%{ctx | picker_ui: %{context: child}})
  end

  defp model_items(context) do
    Enum.filter(AgentModelSource.candidates(context), &model_choice?/1)
  end

  defp model_choice?(item), do: match?({:model, %ModelSelection{}}, item.meta.intent)

  defp request_provider(%{meta: %{intent: {:model, selection}}}),
    do: selection.route.request_provider

  defp connection(session, id \\ "fixture-conversation") do
    %ConnectionSnapshot{
      target: ConnectionTarget.new(session, id, nil, make_ref()),
      credential_readiness: :configured,
      provider_phase: :running,
      model_selection: nil,
      operation: :idle,
      problem: nil
    }
  end
end
