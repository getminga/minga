defmodule MingaEditor.ProjectHomeProviderRegistryTest do
  # Mutates the application-wide ProviderRegistry, so these tests run synchronously.
  # Keeping them separate prevents extension registrations from leaking into async tests.
  use Minga.Test.EditorCase, async: false

  alias Minga.Config.Options
  alias Minga.Test.{Call, HandledObserver, TempDir}
  alias MingaAgent.{Session, SessionManager}
  alias MingaEditor.Agent.{PromptBuffer, StartFailure, TurnRequest, UIState}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.{Conversations, Launchpad}

  setup do
    prev_provider = Options.get(:agent_provider)
    prev_model = Options.get(:agent_model)
    prev_thinking = Options.get(:agent_thinking_level)
    prev_favorites = Options.get(:agent_model_favorites)

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_provider, prev_provider)
      {:ok, _} = Options.set(:agent_model, prev_model)
      {:ok, _} = Options.set(:agent_thinking_level, prev_thinking)
      {:ok, _} = Options.set(:agent_model_favorites, prev_favorites)
    end)

    root = Path.join(Minga.Test.TempDir.create!(), "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    %{root: root}
  end

  defp open_home(ctx, opts) do
    start_editor(
      "",
      Keyword.merge(
        [
          empty: true,
          project_root: ctx.root,
          home: [place: :project, recents: [], git: nil],
          agent_provider_module: MingaAgent.Providers.Native,
          rendering: :disabled
        ],
        opts
      )
    )
  end

  test "picking a Native model on Home launches Native even when :agent_provider is an extension, and colliding catalog specs stay on Native",
       ctx do
    test_pid = self()
    ext_id = "ext-colliding-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: ext_id,
               source: ext_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Colliding Extension"
             )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, ext_id)

    resolver_opts = [
      backend_spec: MingaAgent.ProviderPacks.Native.spec(),
      credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
      models: [native_test_model("gpt-native", "GPT Native", [])],
      providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
    ]

    editor =
      open_home(ctx,
        options_server: options,
        agent_provider_module: nil,
        agent_provider_opts: [
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts: resolver_opts,
          config: %MingaAgent.Config{tool_approval: :none},
          max_retries: 0,
          llm_client: fn model, _messages, _opts ->
            send(test_pid, {:native_llm_called, model.id})
            stream_text_reply("Native reply")
          end
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)

    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {native_idx, _i, _item} =
      Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
        item.label == "GPT Native"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, native_idx}}}
    )

    assert editor_state(editor).shell_runtime.state.modal == :none
    assert home_empty_state(editor_state(editor)).model_label == "GPT Native"

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Use Native"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:native_llm_called, "gpt-native"}

    # A non-ms2 Native model spec whose route prefix collides with an extension ID is not misrouted.
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, :auto)
    {:ok, _} = Minga.Config.Options.set(options, :agent_model, "#{ext_id}:model-one")

    colliding_routes = :"colliding_routes_#{System.unique_integer([:positive])}"
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: colliding_routes})

    route_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "model-one",
        display_name: "Model One",
        reasoning_levels: ["off"]
      )

    {:ok, route_reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        colliding_routes,
        [
          source: {:extension, :colliding_route},
          id: ext_id,
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Colliding Route"
        ],
        config: [models: [route_model]]
      )

    :ok =
      MingaAgent.InferenceRouteRegistry.report_status(
        colliding_routes,
        route_reporter,
        {:ready, "acct"}
      )

    colliding =
      open_home(ctx,
        options_server: options,
        agent_provider_module: nil,
        agent_session_manager: self(),
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [inference_routes: colliding_routes, models: [], providers: []]
        ]
      )

    assert home_empty_state(editor_state(colliding)).provider_status == :connected

    send(
      colliding.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Catalog"}}}
    )

    send(
      colliding.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", _from, {:start_session, start_opts}}
    refute Keyword.get(start_opts, :provider_id) == ext_id
  end

  test "when a selected extension provider goes offline while Native is ready, Home keeps the model picker available and reports why submit failed",
       ctx do
    ext_id = "ext-offline-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: Minga.Test.ScriptedProvider,
        display_name: "Offline Ext"
      )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)
    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "Ready"})

    editor =
      open_home(ctx,
        agent_provider_opts: [
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts: [
            backend_spec: MingaAgent.ProviderPacks.Native.spec(),
            credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
            models: [native_test_model("gpt-fallback", "GPT Fallback", [])],
            providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
          ]
        ]
      )

    Call.replace_state(
      editor.editor,
      &MingaEditor.Commands.Launchpad.select_model(&1, {:provider, ext_id, "Offline Ext"})
    )

    assert home_empty_state(editor_state(editor)).provider_status == :connected

    offline_status = {:unavailable, :disconnected, "Start the extension daemon."}
    :ok = MingaAgent.ProviderRegistry.report_status(reporter, offline_status)

    {:ok, validated_status} = MingaAgent.Provider.Status.new(offline_status)

    send(
      editor.editor,
      {:minga_event, :agent_provider_status_changed,
       %MingaAgent.Provider.StatusChangedEvent{
         provider_id: ext_id,
         display_name: "Offline Ext",
         status: validated_status
       }}
    )

    wait_until(editor, fn st ->
      home_empty_state(st).provider_status == :none
    end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    state = editor_state(editor)
    assert state.workspace.launchpad.composer_text == "Keep draft"
    assert state.shell_runtime.state.notice.message =~ "Start the extension daemon."

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
             state.shell_runtime.state.modal

    send_keys_sync(editor, "<Esc>")
    assert editor_state(editor).shell_runtime.state.modal == :none

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
             editor_state(editor).shell_runtime.state.modal

    {native_idx, _i, _item} =
      Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
        item.label == "GPT Fallback"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, native_idx}}}
    )

    assert home_empty_state(editor_state(editor)).provider_status == :connected
    assert home_empty_state(editor_state(editor)).model_label == "GPT Fallback"
    assert editor_state(editor).workspace.launchpad.composer_text == "Keep draft"
  end

  test "configured_model_summary omits Native configured model when :agent_provider is an extension" do
    ext_id = "ext-summary-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    :ok =
      MingaAgent.ProviderRegistry.register(
        id: ext_id,
        source: ext_source,
        module: Minga.Test.StubProvider,
        display_name: "Ext Summary"
      )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, ext_id)
    {:ok, _} = Minga.Config.Options.set(options, :agent_model, "openai:gpt-4o")

    state =
      MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
      |> then(fn st ->
        %{
          st
          | interaction: %{st.interaction | options_server: options},
            agent_connection: %{
              st.agent_connection
              | agent_provider_module: nil,
                agent_provider_opts: [
                  credential_opts: [env: %{}, credentials_reader: fn _ -> {:ok, %{}} end],
                  model_resolver_opts: [
                    inference_routes: :"ext_summary_routes_#{System.unique_integer([:positive])}",
                    models: [],
                    providers: []
                  ]
                ]
            }
        }
      end)
      |> MingaEditor.State.enter_empty_state()

    assert {:connected, "", ""} = Launchpad.home_summary(state, state.workspace.launchpad)
  end

  test "Home readiness refresh and Send do not call Credentials.snapshot on the Editor process when shared discovery is unavailable",
       ctx do
    options = start_supervised!({Minga.Config.Options, name: nil})

    editor =
      open_home(ctx,
        options_server: options,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    {:module, MingaAgent.Credentials} = Code.ensure_loaded(MingaAgent.Credentials)
    test_pid = self()
    tracer = spawn_link(fn -> collect_credential_calls(test_pid, []) end)
    :erlang.trace_pattern({MingaAgent.Credentials, :snapshot, :_}, true, [])
    :erlang.trace(editor.editor, true, [:call, {:tracer, tracer}])
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep non-blocking"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      _ = editor_state(editor)

      _ = Launchpad.refresh_readiness(editor_state(editor))

      :erlang.trace(editor.editor, false, [:call])
      :erlang.trace(self(), false, [:call])
      ref_editor = :erlang.trace_delivered(editor.editor)
      assert_receive {:trace_delivered, _, ^ref_editor}
      ref_self = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref_self}
      send(tracer, {:take, self()})
      assert_receive {:credential_calls, []}
    after
      :erlang.trace(editor.editor, false, [:call])
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern({MingaAgent.Credentials, :snapshot, :_}, false, [])
      send(tracer, :stop)
    end
  end

  test "ModelDiscovery broadcasts :agent_shared_model_discovery_changed when only :shared_configured changes and invalidates ETS on credential_file_changed" do
    terminate_shared_discovery = fn ->
      case Process.whereis(MingaAgent.ModelDiscovery) do
        pid when is_pid(pid) ->
          _ =
            DynamicSupervisor.terminate_child(MingaAgent.ModelDiscovery.Supervisor, pid)

          :ok

        nil ->
          :ok
      end
    end

    terminate_shared_discovery.()

    prev_model = Minga.Config.Options.get(:agent_model)
    prev_thinking = Minga.Config.Options.get(:agent_thinking_level)
    credentials_path = MingaAgent.Credentials.credentials_path([])
    had_credentials? = File.exists?(credentials_path)
    prev_credentials = if had_credentials?, do: File.read!(credentials_path), else: nil

    on_exit(fn ->
      {:ok, _} = Minga.Config.Options.set(:agent_model, prev_model)
      {:ok, _} = Minga.Config.Options.set(:agent_thinking_level, prev_thinking)

      if had_credentials? do
        File.write!(credentials_path, prev_credentials)
      else
        File.rm(credentials_path)
      end

      terminate_shared_discovery.()
    end)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()

    assert :ok = MingaAgent.Credentials.store("openai", "sk-shared-discovery-test")

    Minga.Events.subscribe(:agent_shared_model_discovery_changed)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])

    assert {:ok, candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

    assert {:ok, %MingaAgent.Credentials.Snapshot{}} =
             MingaAgent.ModelDiscovery.cached_shared_credentials()

    reasoning_candidate =
      Enum.find(candidates, fn candidate ->
        candidate.selection.route.request_provider == :openai and
          Enum.count(candidate.selection.policy.reasoning.options, &(&1 != "default")) >= 2
      end)

    assert reasoning_candidate != nil
    model_spec = MingaAgent.ModelSelection.id(reasoning_candidate.selection)

    [level1, level2 | _] =
      Enum.reject(reasoning_candidate.selection.policy.reasoning.options, &(&1 == "default"))

    drain_shared_discovery_events()
    {:ok, _} = Minga.Config.Options.set(:agent_model, model_spec)
    {:ok, _} = Minga.Config.Options.set(:agent_thinking_level, level1)
    assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}

    assert {:ok, {:ok, %{policy: %{reasoning: %{effort: ^level1}}}}} =
             await_shared_configured(model_spec, level1)

    # Flush any prior broadcasts before changing only :agent_thinking_level.
    drain_shared_discovery_events()

    {:ok, _} = Minga.Config.Options.set(:agent_thinking_level, level2)
    assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}

    assert {:ok, ^candidates, _notice, _token} = MingaAgent.ModelDiscovery.cached_shared()

    assert {:ok, {:ok, %{policy: %{reasoning: %{effort: ^level2}}}}} =
             MingaAgent.ModelDiscovery.cached_shared_configured(model_spec)

    File.rm!(credentials_path)
    :ok = MingaAgent.ModelDiscovery.credential_file_changed(credentials_path, :api_key)

    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_credentials()
    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_configured(model_spec)
  end

  test "Home readiness, pick_model, and Send do not wait on a busy ProviderRegistry", ctx do
    ext_id = "ext-busy-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: Minga.Test.StubProvider,
        display_name: "Busy Extension"
      )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    :ok =
      MingaAgent.ProviderRegistry.report_status(
        reporter,
        {:unavailable, :auth_required, "Run busy login"}
      )

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, ext_id)

    editor =
      open_home(ctx,
        options_server: options,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _ -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: :"busy_routes_#{System.unique_integer([:positive])}",
            models: [],
            providers: []
          ]
        ]
      )

    :sys.replace_state(editor.editor, fn st ->
      home =
        Launchpad.select_model(st.workspace.launchpad, {:provider, ext_id, "Busy Extension"})

      %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
    end)

    registry_pid = GenServer.whereis(MingaAgent.ProviderRegistry)
    :sys.suspend(registry_pid)

    try do
      st = Launchpad.refresh_readiness(editor_state(editor))
      assert home_empty_state(st).provider_status == :none
      refute Launchpad.any_provider_ready?(st)

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
               editor_state(editor).shell_runtime.state.modal

      send_keys_sync(editor, "<Esc>")

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft while busy"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      after_submit = editor_state(editor)
      assert after_submit.workspace.launchpad.composer_text == "Keep draft while busy"
      assert after_submit.conversations == %{}

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
               after_submit.shell_runtime.state.modal
    after
      :sys.resume(registry_pid)
    end
  end

  test "Home waits for exact ModelResolver outcome during rebuild instead of falling back to fuzzy picker matching",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("openai", "sk-rebuild-test")

    Minga.Events.subscribe(:agent_shared_model_discovery_changed)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    first = Enum.find(candidates, &(&1.selection.route.request_provider == :openai))
    assert first != nil

    {:ok, _} =
      Minga.Config.Options.set(:agent_model, MingaAgent.ModelSelection.id(first.selection))

    drain_shared_discovery_events()

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
    :sys.suspend(discovery_pid)

    try do
      # Change :agent_model to an exact ms2 reference with a wrong route suffix while discovery is blocked.
      ambiguous_or_wrong_suffix = MingaAgent.ModelSelection.id(first.selection) <> ":wrong-route"
      {:ok, _} = Minga.Config.Options.set(:agent_model, ambiguous_or_wrong_suffix)

      waiting_state = editor_state(editor)
      assert home_empty_state(waiting_state).provider_status == :installing
      assert Launchpad.discovery_loading?(waiting_state)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Wait during rebuild"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      queued = editor_state(editor)
      assert queued.workspace.launchpad.pending_submit?
      assert queued.workspace.launchpad.composer_text == "Wait during rebuild"
      assert queued.conversations == %{}
    after
      :sys.resume(discovery_pid)
    end

    assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}
    _ = MingaAgent.ModelDiscovery.await_shared()

    settled = editor_state(editor)
    assert home_empty_state(settled).provider_status == :none
    refute Launchpad.discovery_loading?(settled)
    assert settled.workspace.launchpad.composer_text == "Wait during rebuild"
    assert settled.conversations == %{}

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
             settled.shell_runtime.state.modal
  end

  test "cold launch exposes loading state, preserves draft, and sends once discovery settles",
       ctx do
    test_pid = self()
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("openai", "sk-cold-launch-test")

    candidate =
      [
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :file}, nil),
        apple_discovery: {:error, :unsupported}
      ]
      |> MingaAgent.ModelResolver.candidates()
      |> Enum.find(&(&1.selection.route.request_provider == :openai))

    assert candidate != nil
    model_id = candidate.selection.route.model_id
    model_spec = MingaAgent.ModelSelection.id(candidate.selection)
    {:ok, _} = Options.set(:agent_model, model_spec)

    {:ok, discovery_pid} =
      DynamicSupervisor.start_child(
        MingaAgent.ModelDiscovery.Supervisor,
        MingaAgent.ModelDiscovery
      )

    :sys.replace_state(discovery_pid, fn state ->
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})
      state
    end)

    :sys.suspend(discovery_pid)

    try do
      editor =
        open_home(ctx,
          events_registry: Minga.Events.default_registry(),
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn model, _messages, _opts ->
              send(test_pid, {:cold_launch_llm_request, model.id})
              stream_text_reply("Cold launch reply")
            end
          ]
        )

      cold_state = editor_state(editor)
      cold_model = home_empty_state(cold_state)
      assert cold_model.provider_status == :installing
      assert cold_model.installing_label == "Checking models…"
      assert Launchpad.discovery_loading?(cold_state)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Cold launch prompt"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      pending_state = editor_state(editor)
      assert pending_state.workspace.launchpad.composer_text == "Cold launch prompt"
      assert pending_state.workspace.launchpad.pending_submit?
      assert pending_state.shell_runtime.state.modal == :none
      assert pending_state.conversations == %{}

      :sys.resume(discovery_pid)

      Minga.Events.subscribe(:agent_shared_model_discovery_changed)
      :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
      assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

      assert_receive {:cold_launch_llm_request, ^model_id}

      sent_state = editor_state(editor)
      id = MingaEditor.State.Conversations.focused_id(sent_state)
      assert is_binary(id)
      refute MingaEditor.Input.EmptyState.showing_home?(sent_state)
      assert sent_state.workspace.launchpad.composer_text == ""
      refute sent_state.workspace.launchpad.pending_submit?
      assert {:ok, conv} = MingaEditor.State.Conversations.fetch(sent_state, id)
      assert conv.ui.panel.model_name == candidate.selection.route.display_name
    after
      if Process.alive?(discovery_pid), do: :sys.resume(discovery_pid)
    end
  end

  test "cold launch opens model picker instead of provider setup while discovery is loading",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("openai", "sk-cold-picker-test")

    {:ok, discovery_pid} =
      DynamicSupervisor.start_child(
        MingaAgent.ModelDiscovery.Supervisor,
        MingaAgent.ModelDiscovery
      )

    :sys.replace_state(discovery_pid, fn state ->
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})
      state
    end)

    :sys.suspend(discovery_pid)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    try do
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               editor_state(editor).shell_runtime.state.modal
    after
      :sys.resume(discovery_pid)
    end

    await_picker_fetch(editor)

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
             editor_state(editor).shell_runtime.state.modal

    assert pui.activation_offer.items != []
  end

  test "ModelDiscovery.shared_loading?/0 returns false when shared :build fails with :error status" do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}
      %{state | jobs: Map.put(state.jobs, ref, {:shared, :build, version})}
    end)

    Minga.Events.subscribe(:agent_shared_model_discovery_changed)
    send(discovery_pid, {ref, :error})
    assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}

    assert [{:shared_status, :error}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    refute MingaAgent.ModelDiscovery.shared_loading?()
    refute MingaAgent.ModelDiscovery.shared_ready?()
  end

  test "pending_submit? clears on blur or model picker and never auto-sends underneath an open modal",
       ctx do
    test_pid = self()
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("openai", "sk-pending-guard-test")

    candidate =
      [
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :file}, nil),
        apple_discovery: {:error, :unsupported}
      ]
      |> MingaAgent.ModelResolver.candidates()
      |> Enum.find(&(&1.selection.route.request_provider == :openai))

    assert candidate != nil
    {:ok, _} = Options.set(:agent_model, MingaAgent.ModelSelection.id(candidate.selection))

    {:ok, discovery_pid} =
      DynamicSupervisor.start_child(
        MingaAgent.ModelDiscovery.Supervisor,
        MingaAgent.ModelDiscovery
      )

    :sys.replace_state(discovery_pid, fn state ->
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})
      state
    end)

    :sys.suspend(discovery_pid)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          config: %MingaAgent.Config{tool_approval: :none},
          max_retries: 0,
          llm_client: fn model, _messages, _opts ->
            send(test_pid, {:unexpected_auto_send, model.id})
            stream_text_reply("Unexpected")
          end
        ]
      )

    try do
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Draft cancelled by picker"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert editor_state(editor).workspace.launchpad.pending_submit?

      # Opening the model picker clears pending_submit? so settling discovery does not auto-send.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      after_picker = editor_state(editor)
      refute after_picker.workspace.launchpad.pending_submit?

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               after_picker.shell_runtime.state.modal

      # Blurring and toggling focus from composer also clear pending_submit?.
      blurred =
        after_picker.workspace.launchpad
        |> Launchpad.focus_composer()
        |> Launchpad.mark_pending_submit()
        |> Launchpad.blur_composer([])

      refute blurred.pending_submit?

      toggled =
        after_picker.workspace.launchpad
        |> Launchpad.focus_composer()
        |> Launchpad.mark_pending_submit()
        |> Launchpad.toggle_composer_focus([])

      refute toggled.pending_submit?
    after
      :sys.resume(discovery_pid)
    end

    Minga.Events.subscribe(:agent_shared_model_discovery_changed)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

    # Even if pending_submit? is set while a modal is open, resume_pending_submit does not fire.
    modal_state =
      editor_state(editor)
      |> then(fn st ->
        home = Launchpad.mark_pending_submit(st.workspace.launchpad)
        %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
      end)
      |> MingaEditor.Commands.Launchpad.resume_pending_submit()

    assert modal_state.conversations == %{}
    assert modal_state.workspace.launchpad.composer_text == "Draft cancelled by picker"
    assert editor_state(editor).conversations == %{}
    refute_receive {:unexpected_auto_send, _}
  end

  test "cold Send when discovery settles with zero models leaves loading, preserves draft, reports reason, and opens setup",
       ctx do
    {:ok, _} = Options.set(:agent_model, nil)
    {discovery_pid, build_ref, _apple_ref} = hold_shared_cold_discovery(apple_ready?: false)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    assert home_empty_state(editor_state(editor)).provider_status == :installing

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "No models draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?
    assert editor_state(editor).shell_runtime.state.modal == :none

    send(discovery_pid, {build_ref, {[], nil, 0, %{}, nil}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert home_empty_state(settled).provider_status == :none
    refute Launchpad.discovery_loading?(settled)
    assert settled.workspace.launchpad.composer_text == "No models draft"
    refute settled.workspace.launchpad.pending_submit?
    assert settled.shell_runtime.state.notice.message =~ "No Agent provider"
    assert settled.conversations == %{}
  end

  test "cold launch with configured Apple model stays loading if :build finishes before a successful Apple probe",
       ctx do
    {:ok, _} = Options.set(:agent_model, "apple:system")
    {discovery_pid, build_ref, apple_ref} = hold_shared_cold_discovery(apple_ready?: true)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Apple cold prompt"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    # First :build completes before :apple probe settles: Home stays loading and does not cache :unsupported.
    send(discovery_pid, {build_ref, {[], nil, 0, %{}, nil}})
    _ = Call.state(discovery_pid)

    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert MingaAgent.ModelDiscovery.shared_loading?()
    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_configured("apple:system")

    still_waiting = editor_state(editor)
    assert still_waiting.workspace.launchpad.pending_submit?
    assert still_waiting.workspace.launchpad.composer_text == "Apple cold prompt"
    assert still_waiting.shell_runtime.state.modal == :none
    assert still_waiting.conversations == %{}

    # Now the Apple probe finishes with a supported device: rebuild resolves Apple and resumes Send.
    send(discovery_pid, {apple_ref, {:ok, 4096}})

    wait_until(editor, fn st ->
      is_binary(MingaEditor.State.Conversations.focused_id(st))
    end)

    assert {:ok,
            {:ok, %MingaAgent.ModelSelection{route: %{request_provider: :apple}} = apple_sel}} =
             MingaAgent.ModelDiscovery.cached_shared_configured("apple:system")

    sent_state = editor_state(editor)
    id = MingaEditor.State.Conversations.focused_id(sent_state)
    assert sent_state.workspace.launchpad.composer_text == ""
    refute sent_state.workspace.launchpad.pending_submit?
    assert {:ok, conv} = MingaEditor.State.Conversations.fetch(sent_state, id)
    assert conv.ui.panel.provider_name == "apple"

    assert conv.ui.panel.model_name == MingaAgent.ModelSelection.id(apple_sel) or
             conv.ui.panel.model_name =~ "Apple Intelligence"
  end

  test "cold launch with unconfigured model stays loading if :build finishes with zero models before Apple probe settles",
       ctx do
    {:ok, _} = Options.set(:agent_model, nil)
    {discovery_pid, build_ref, apple_ref} = hold_shared_cold_discovery(apple_ready?: true)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Unconfigured Apple prompt"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    send(discovery_pid, {build_ref, {[], nil, 0, %{}, nil}})
    _ = Call.state(discovery_pid)

    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    still_waiting = editor_state(editor)
    assert home_empty_state(still_waiting).provider_status == :installing
    assert still_waiting.workspace.launchpad.pending_submit?
    assert still_waiting.workspace.launchpad.composer_text == "Unconfigured Apple prompt"
    assert still_waiting.shell_runtime.state.modal == :none

    send(discovery_pid, {apple_ref, {:ok, 4096}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}},
        st.shell_runtime.state.modal
      )
    end)

    await_picker_fetch(editor)

    settled = editor_state(editor)
    assert Launchpad.any_provider_ready?(settled)
    assert settled.workspace.launchpad.composer_text == "Unconfigured Apple prompt"
    refute settled.workspace.launchpad.pending_submit?

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
             settled.shell_runtime.state.modal

    assert Enum.any?(pui.activation_offer.items, fn {_id, _idx, item} ->
             item.label =~ "Apple"
           end)

    assert settled.shell_runtime.state.notice.message =~
             "Choose a model for your next chat."

    assert settled.conversations == %{}
  end

  test "cold Send resumes after failed :credentials when in-flight :apple job finishes", ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    {:ok, _} = Options.set(:agent_model, nil)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    cred_ref = make_ref()
    apple_ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      cred_version = {context.generation, 1, context.version}
      apple_version = {context.generation, 4, context.apple_version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | snapshot: nil,
          candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          apple: nil
      }

      jobs =
        state.jobs
        |> Map.put(cred_ref, {:shared, :credentials, cred_version})
        |> Map.put(apple_ref, {:shared, :apple, apple_version})

      %{state | contexts: Map.put(state.contexts, :shared, updated_context), jobs: jobs}
    end)

    # :credentials fails before :apple finishes: snapshot remains nil and :shared_status stays :loading.
    send(discovery_pid, {cred_ref, {:error, :enoent}})
    _ = Call.state(discovery_pid)
    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Creds failed then apple"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    waiting = editor_state(editor)
    assert waiting.workspace.launchpad.pending_submit?
    assert home_empty_state(waiting).provider_status == :installing
    assert waiting.shell_runtime.state.modal == :none

    # Completing :apple while snapshot is nil leaves rebuild as a no-op; tap_sync_shared_status broadcasts settlement.
    send(discovery_pid, {apple_ref, {:ok, 4096}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert [{:shared_status, :ready}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    refute Launchpad.discovery_loading?(settled)
    assert settled.workspace.launchpad.composer_text == "Creds failed then apple"
    refute settled.workspace.launchpad.pending_submit?
    assert settled.shell_runtime.state.notice.message =~ "Could not read model credentials."
    assert settled.conversations == %{}
  end

  test "configured Native model whose first :credentials job fails stops pending, preserves draft, explains failure, and opens setup",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    {:ok, _} = Options.set(:agent_model, "anthropic:claude-sonnet-4-20250514")
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    cred_ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      cred_version = {context.generation, 1, context.version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_credentials)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | snapshot: nil,
          candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          apple: {:error, :unsupported}
      }

      %{
        state
        | contexts: Map.put(state.contexts, :shared, updated_context),
          jobs: Map.put(state.jobs, cred_ref, {:shared, :credentials, cred_version})
      }
    end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Configured creds fail"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?
    assert Launchpad.discovery_loading?(editor_state(editor))

    send(discovery_pid, {cred_ref, {:error, :enoent}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert MingaAgent.ModelDiscovery.shared_ready?()

    assert {:error, "Could not read model credentials."} =
             MingaAgent.ModelDiscovery.shared_credentials_error()

    refute Launchpad.discovery_loading?(settled)
    refute Launchpad.send_ready?(settled)
    assert settled.workspace.launchpad.composer_text == "Configured creds fail"
    refute settled.workspace.launchpad.pending_submit?
    assert settled.shell_runtime.state.notice.message =~ "Could not read model credentials."
    assert settled.conversations == %{}
  end

  test "Home choice differing from global default routes Send while an unrelated extension installs, and unready Home stays on Home",
       ctx do
    global_ext = "ext-global-#{System.unique_integer([:positive])}"
    chosen_ext = "ext-chosen-#{System.unique_integer([:positive])}"
    global_source = {:extension, String.to_atom(global_ext)}
    chosen_source = {:extension, String.to_atom(chosen_ext)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: global_ext,
               source: global_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Global Ext"
             )

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: chosen_ext,
               source: chosen_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Chosen Ext"
             )

    prev_provider = Options.get(:agent_provider)

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_provider, prev_provider)
      MingaAgent.ProviderRegistry.unregister_source(global_source)
      MingaAgent.ProviderRegistry.unregister_source(chosen_source)
    end)

    {:ok, _} = Options.set(:agent_provider, global_ext)

    install_job = %Minga.Extension.InstallJob{
      Minga.Extension.InstallJob.new(:unrelated_ext, :hex, make_ref())
      | stage: :compiling
    }

    install_event = Minga.Extension.InstallChangedEvent.new(install_job, [install_job])

    editor =
      open_home(ctx,
        agent_provider_module: nil,
        agent_session_manager: self()
      )

    send(editor.editor, {:minga_event, :extension_install_changed, install_event})

    chosen_choice = {:provider_model, chosen_ext, "chosen-model", "Chosen Model"}

    Call.replace_state(editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(st, chosen_choice)
    end)

    before_send = editor_state(editor)
    assert home_empty_state(before_send).provider_status == :installing
    assert Launchpad.send_ready?(before_send)
    assert Launchpad.resolved_model_choice(before_send) == chosen_choice

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Install-time send"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", _from, {:start_session, started_opts}}
    assert Keyword.get(started_opts, :provider_id) == chosen_ext
    assert Keyword.get(started_opts, :model_name) == "chosen-model"
    assert editor_state(editor).workspace.launchpad.composer_text == ""

    # When no provider/model is runnable while an unrelated extension installs, Send keeps draft on Home.
    MingaAgent.ProviderRegistry.unregister_source(global_source)
    MingaAgent.ProviderRegistry.unregister_source(chosen_source)
    isolated_creds = Path.join(Minga.Test.TempDir.create!(), "missing-credentials.json")
    {:ok, _} = Options.set(:agent_provider, :native)

    unready_editor =
      open_home(ctx,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [credentials_path: isolated_creds, env: %{}]
        ]
      )

    send(unready_editor.editor, {:minga_event, :extension_install_changed, install_event})
    unready_state = editor_state(unready_editor)
    assert home_empty_state(unready_state).provider_status == :installing
    refute Launchpad.send_ready?(unready_state)

    send(
      unready_editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Unready install draft"}}}
    )

    send(
      unready_editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    after_unready_send = editor_state(unready_editor)
    assert after_unready_send.workspace.launchpad.composer_text == "Unready install draft"
    assert after_unready_send.conversations == %{}

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
             after_unready_send.shell_runtime.state.modal
  end

  test "failed :credentials refresh clears prior snapshot so :option_changed and in-flight :build cannot restore stale credentials" do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("anthropic", "sk-ant-valid")

    {:ok, _} = Options.set(:agent_model, "anthropic:claude-sonnet-4-20250514")
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, initial_candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    assert initial_candidates != []

    initial_spec = MingaAgent.ModelSelection.id(hd(initial_candidates).selection)
    {:ok, _} = Options.set(:agent_model, initial_spec)
    assert {:ok, _, _, _} = MingaAgent.ModelDiscovery.await_shared()

    assert {:ok, {:ok, %MingaAgent.ModelSelection{}}} =
             MingaAgent.ModelDiscovery.cached_shared_configured(initial_spec)

    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
    cred_ref = make_ref()
    stale_build_ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}

      jobs =
        state.jobs
        |> Map.put(cred_ref, {:shared, :credentials, version})
        |> Map.put(stale_build_ref, {:shared, :build, version})

      %{state | jobs: jobs}
    end)

    # Refresh :credentials fails after prior valid snapshot while an earlier :build was in flight.
    send(discovery_pid, {cred_ref, {:error, :eacces}})
    _ = Call.state(discovery_pid)

    assert {:error, "Could not read model credentials."} =
             MingaAgent.ModelDiscovery.shared_credentials_error()

    assert {:ok, {:error, {:route_unavailable, "Could not read model credentials."}}} =
             MingaAgent.ModelDiscovery.cached_shared_configured(initial_spec)

    # Stale in-flight :build completes with old candidates, then :option_changed triggers rebuild.
    send(
      discovery_pid,
      {stale_build_ref,
       {initial_candidates, nil, 0, %{}, {initial_spec, {:ok, hd(initial_candidates).selection}}}}
    )

    other_spec =
      Enum.find_value(initial_candidates, "anthropic:claude-haiku-4-5-20251001", fn c ->
        id = MingaAgent.ModelSelection.id(c.selection)
        if id != initial_spec, do: id
      end)

    {:ok, _} = Options.set(:agent_model, other_spec)
    _ = Call.state(discovery_pid)

    assert {:ok, [], "Could not read model credentials.", _token} =
             MingaAgent.ModelDiscovery.cached_shared()

    assert {:ok, {:error, {:route_unavailable, "Could not read model credentials."}}} =
             MingaAgent.ModelDiscovery.cached_shared_configured(other_spec)

    assert [{:shared_status, :ready}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
  end

  test "dirty :build failure triggers replacement build for newer inputs and settles instead of sticking on :loading",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    prev_favorites = Options.get(:agent_model_favorites)

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_model_favorites, prev_favorites)
      terminate_shared.()
    end)

    {:ok, _} = Options.set(:agent_model, nil)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    build_ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          dirty?: false,
          build_failed?: false,
          apple: {:error, :unsupported}
      }

      %{
        state
        | contexts: Map.put(state.contexts, :shared, updated_context),
          jobs: Map.put(state.jobs, build_ref, {:shared, :build, version})
      }
    end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Dirty build failure draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    # While the initial :build is in flight, a newer option update marks the context dirty.
    {:ok, _} = Options.set(:agent_model_favorites, ["anthropic:claude-sonnet-4-20250514"])
    _ = Call.state(discovery_pid)
    assert Map.fetch!(Call.state(discovery_pid).contexts, :shared).dirty?

    # Now the initial :build fails via {:DOWN, build_ref, ...}: replacement build runs and settles cleanly.
    send(discovery_pid, {:DOWN, build_ref, :process, self(), :killed})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    refute Launchpad.discovery_loading?(settled)
    refute settled.workspace.launchpad.pending_submit?
    assert settled.workspace.launchpad.composer_text == "Dirty build failure draft"
    refute Map.fetch!(Call.state(discovery_pid).contexts, :shared).dirty?
    refute MingaAgent.ModelDiscovery.shared_loading?()
  end

  test "cold contributed Native route keeps first Send pending during delayed initial probe and sends once",
       ctx do
    {credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    uniq = System.unique_integer([:positive])
    route_id = "delayed-route-#{uniq}"
    route_source = {:extension, String.to_atom(route_id)}
    model_id = "delayed-model-#{uniq}"

    {:ok, _script} =
      MingaAgent.Test.FixtureInferenceRoute.script(
        model_id,
        [
          {:events, [{:text, "Delayed route reply"}, {:finish, :stop}]},
          {:error, :unexpected_duplicate}
        ],
        self()
      )

    route_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: model_id,
        display_name: "Delayed Model",
        reasoning_levels: ["off"]
      )

    {:ok, _reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        MingaAgent.InferenceRouteRegistry,
        [
          source: route_source,
          id: route_id,
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Delayed Route"
        ],
        config: [models: [route_model]]
      )

    on_exit(fn -> MingaAgent.InferenceRouteRegistry.unregister_source(route_source) end)

    File.mkdir_p!(Path.dirname(credentials_path))

    File.write!(
      credentials_path,
      JSON.encode!(%{
        "routes" => %{
          route_id => %{
            "env" => %{
              "FIXTURE_AVAILABILITY" => "hang",
              "FIXTURE_PROBE_CONTROL" =>
                MingaAgent.Test.FixtureInferenceRoute.observer_env(self())
            }
          }
        }
      })
    )

    {:ok, _} = Options.set(:agent_model, "#{route_id}:#{model_id}")

    # Trigger cold shared discovery while the route's initial availability probe hangs.
    Minga.Events.subscribe(:agent_shared_model_discovery_changed)
    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert_receive {:fixture_availability_worker, ^route_id, worker_pid}

    # Wait until the initial :build settles while {:route, route_id, _} is still in flight.
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
    await_shared_build_ready(discovery_pid)

    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert MingaAgent.ModelDiscovery.shared_loading?()

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Delayed route draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    waiting = editor_state(editor)
    assert waiting.workspace.launchpad.pending_submit?
    assert home_empty_state(waiting).provider_status == :installing
    assert Launchpad.discovery_loading?(waiting)
    assert waiting.workspace.launchpad.composer_text == "Delayed route draft"
    assert waiting.shell_runtime.state.modal == :none
    assert waiting.conversations == %{}
    refute EffectScheduler.active?(waiting.effect_scheduler, TurnRequest)
    refute_received {:fixture_route_request, ^model_id, _}

    # Release the delayed probe as ready: Home settles and forwards the draft to the route once.
    send(worker_pid, {:fixture_release_probe, {:ready, "delayed@example.com"}})

    assert_receive {:fixture_route_request, ^model_id, request}

    assert Enum.any?(request.messages, fn msg ->
             inspect(msg) =~ "Delayed route draft"
           end)

    wait_until(editor, fn st ->
      is_binary(MingaEditor.State.Conversations.focused_id(st)) and
        not st.workspace.launchpad.pending_submit?
    end)

    settled = editor_state(editor)
    assert settled.workspace.launchpad.composer_text == ""
    refute settled.workspace.launchpad.pending_submit?
    assert_single_home_turn(settled, "Delayed route draft", "Delayed route reply")
    refute_received {:fixture_route_request, ^model_id, _}
  end

  defmodule DelayedGatewayRoute do
    @moduledoc false
    @behaviour MingaAgent.InferenceRoute

    alias MingaAgent.Test.FixtureInferenceRoute

    @impl true
    @spec models(keyword()) :: [MingaAgent.InferenceRoute.Model.t()]
    def models(config) do
      {_availability, models} = saved_catalog(config)
      models
    end

    @impl true
    @spec saved_catalog(keyword()) ::
            {MingaAgent.InferenceRoute.availability(), [MingaAgent.InferenceRoute.Model.t()]}
    def saved_catalog(config), do: Keyword.fetch!(config, :saved_catalog)

    @impl true
    @spec discover(keyword(), MingaAgent.InferenceRoute.route_credential()) ::
            {MingaAgent.InferenceRoute.availability(),
             [MingaAgent.InferenceRoute.Model.t()] | :keep_models}
    def discover(config, _credential) do
      owner = Keyword.fetch!(config, :probe_owner)
      route_id = Keyword.fetch!(config, :route_id)
      send(owner, {:gateway_discover_worker, route_id, self()})

      receive do
        {:release_gateway_discover, result} -> result
      end
    end

    @impl true
    @spec stream(MingaAgent.InferenceRoute.Request.t()) ::
            {:ok, MingaAgent.InferenceRoute.Response.t()} | {:error, term()}
    def stream(request), do: FixtureInferenceRoute.stream(request)

    @impl true
    @spec classify_error(term()) :: {MingaAgent.Event.Error.kind(), String.t()}
    def classify_error(reason), do: FixtureInferenceRoute.classify_error(reason)
  end

  for saved_mode <- [:empty_saved_catalog, :saved_catalog_with_model] do
    test "delayed gateway live catalog (#{saved_mode}) keeps first Send pending until live probe finishes and sends once",
         ctx do
      {credentials_path, terminate_shared} = setup_clean_shared_discovery()
      on_exit(terminate_shared)

      uniq = System.unique_integer([:positive])
      route_id = "live-catalog-#{unquote(saved_mode)}-#{uniq}"
      route_source = {:extension, String.to_atom(route_id)}
      model_id = "live-model-#{uniq}"
      gateway_url = "https://gateway.example/#{uniq}"

      {:ok, _script} =
        MingaAgent.Test.FixtureInferenceRoute.script(
          model_id,
          [
            {:events, [{:text, "Gateway live reply"}, {:finish, :stop}]},
            {:error, :unexpected_duplicate}
          ],
          self()
        )

      live_model =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: model_id,
          display_name: "Gateway Live Model",
          reasoning_levels: ["off"]
        )

      saved_models =
        case unquote(saved_mode) do
          :empty_saved_catalog -> []
          :saved_catalog_with_model -> [live_model]
        end

      {:ok, _reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          MingaAgent.InferenceRouteRegistry,
          [
            source: route_source,
            id: route_id,
            module: DelayedGatewayRoute,
            display_name: "Delayed Gateway"
          ],
          config: [
            route_id: route_id,
            probe_owner: self(),
            saved_catalog: {{:ready, gateway_url}, saved_models}
          ]
        )

      on_exit(fn -> MingaAgent.InferenceRouteRegistry.unregister_source(route_source) end)

      if unquote(saved_mode) == :saved_catalog_with_model do
        {:ok, entry} =
          MingaAgent.InferenceRouteRegistry.lookup(MingaAgent.InferenceRouteRegistry, route_id)

        {:ok, catalog} = MingaAgent.InferenceRouteRegistry.read_initial_catalog(entry)

        assert {:ok, _installed} =
                 MingaAgent.InferenceRouteRegistry.install_initial_catalog(
                   MingaAgent.InferenceRouteRegistry,
                   entry,
                   catalog
                 )
      end

      File.mkdir_p!(Path.dirname(credentials_path))

      File.write!(
        credentials_path,
        JSON.encode!(%{"routes" => %{route_id => %{"env" => %{"TOKEN" => "test-token"}}}})
      )

      {:ok, _} = Options.set(:agent_model, "#{route_id}:#{model_id}")

      Minga.Events.subscribe(:agent_shared_model_discovery_changed)
      :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
      assert_receive {:gateway_discover_worker, ^route_id, worker_pid}

      discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
      await_shared_build_ready(discovery_pid)

      assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
      assert MingaAgent.ModelDiscovery.shared_route_pending?(route_id)

      editor =
        open_home(ctx,
          events_registry: Minga.Events.default_registry(),
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: []
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Gateway live draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      waiting = editor_state(editor)
      assert waiting.workspace.launchpad.pending_submit?
      assert home_empty_state(waiting).provider_status == :installing
      assert Launchpad.discovery_loading?(waiting)
      assert waiting.workspace.launchpad.composer_text == "Gateway live draft"
      assert waiting.shell_runtime.state.modal == :none
      assert waiting.conversations == %{}
      refute EffectScheduler.active?(waiting.effect_scheduler, TurnRequest)
      refute_received {:fixture_route_request, ^model_id, _}

      # Release the live discover probe with the live catalog: Home sends once.
      send(worker_pid, {:release_gateway_discover, {{:ready, gateway_url}, [live_model]}})

      assert_receive {:fixture_route_request, ^model_id, request}

      assert Enum.any?(request.messages, fn msg ->
               inspect(msg) =~ "Gateway live draft"
             end)

      wait_until(editor, fn st ->
        is_binary(MingaEditor.State.Conversations.focused_id(st)) and
          not st.workspace.launchpad.pending_submit?
      end)

      settled = editor_state(editor)
      assert settled.workspace.launchpad.composer_text == ""
      refute settled.workspace.launchpad.pending_submit?
      refute MingaAgent.ModelDiscovery.shared_route_pending?(route_id)
      assert_single_home_turn(settled, "Gateway live draft", "Gateway live reply")
      refute_received {:fixture_route_request, ^model_id, _}
    end
  end

  test "unconfigured cold Send with stored API key waits for held first :build and starts with resolved default model",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("anthropic", "sk-ant-held-build")
    {:ok, _} = Options.set(:agent_model, nil)

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, real_candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    assert real_candidates != []

    assert {:ok, %MingaAgent.Credentials.Snapshot{}} =
             MingaAgent.ModelDiscovery.cached_shared_credentials()

    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
    build_ref = make_ref()

    # Keep :shared_credentials populated while deleting :shared to simulate the first :build still running.
    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          apple: {:error, :unsupported}
      }

      %{
        state
        | contexts: Map.put(state.contexts, :shared, updated_context),
          jobs: Map.put(state.jobs, build_ref, {:shared, :build, version})
      }
    end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [],
        agent_session_manager: self()
      )

    before_send = editor_state(editor)
    assert home_empty_state(before_send).provider_status == :installing
    refute Launchpad.send_ready?(before_send)
    assert Launchpad.discovery_loading?(before_send)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Held first build draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    waiting = editor_state(editor)
    assert waiting.workspace.launchpad.pending_submit?
    assert waiting.workspace.launchpad.composer_text == "Held first build draft"
    refute_receive {:"$gen_call", _from, {:start_session, _}}, 50

    # Complete the held first :build: Home resolves the default selection and starts the session with it.
    expected_candidate = Launchpad.default_candidate(real_candidates)
    assert expected_candidate != nil

    send(discovery_pid, {build_ref, {real_candidates, nil, 0, %{}, nil}})

    assert_receive {:"$gen_call", _from, {:start_session, started_opts}}

    assert Keyword.get(started_opts, :model_name) ==
             MingaAgent.ModelSelection.id(expected_candidate.selection)

    assert Keyword.get(started_opts, :provider_name) ==
             expected_candidate.selection.route.model_provider

    assert Keyword.get(started_opts, :provider_id) == "native"
    settled = editor_state(editor)
    assert settled.workspace.launchpad.composer_text == ""
    refute settled.workspace.launchpad.pending_submit?
  end

  test "unconfigured cold Send surfaces terminal :build failure in notice while preserving draft",
       ctx do
    {:ok, _} = Options.set(:agent_model, nil)
    {discovery_pid, build_ref, _apple_ref} = hold_shared_cold_discovery(apple_ready?: false)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Unconfigured build fail"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    send(discovery_pid, {:DOWN, build_ref, :process, self(), :killed})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert [{:shared_status, :error}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    refute Launchpad.discovery_loading?(settled)
    refute Launchpad.send_ready?(settled)
    assert settled.workspace.launchpad.composer_text == "Unconfigured build fail"
    refute settled.workspace.launchpad.pending_submit?

    assert settled.shell_runtime.state.notice.message =~
             "Could not prepare available models."

    assert settled.conversations == %{}
  end

  test "unconfigured cold Send surfaces terminal :build failure instead of /model when :shared_credentials is populated and :shared is unavailable",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    assert :ok = MingaAgent.Credentials.store("anthropic", "sk-ant-build-error")
    {:ok, _} = Options.set(:agent_model, nil)

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

    assert {:ok, %MingaAgent.Credentials.Snapshot{}} =
             MingaAgent.ModelDiscovery.cached_shared_credentials()

    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)
    build_ref = make_ref()

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          apple: {:error, :unsupported}
      }

      %{
        state
        | contexts: Map.put(state.contexts, :shared, updated_context),
          jobs: Map.put(state.jobs, build_ref, {:shared, :build, version})
      }
    end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Populated creds build fail"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    # First :build fails while :shared_credentials stays populated; clear :shared before settlement check.
    send(discovery_pid, {:DOWN, build_ref, :process, self(), :killed})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    # Also verify directly that :shared_status == :error + :shared == :unavailable + populated :shared_credentials
    # does not report any_provider_ready? or mask the build failure notice.
    :sys.replace_state(discovery_pid, fn state ->
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      state
    end)

    settled = Launchpad.refresh_readiness(editor_state(editor))
    assert [{:shared_status, :error}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared()

    assert {:ok, %MingaAgent.Credentials.Snapshot{}} =
             MingaAgent.ModelDiscovery.cached_shared_credentials()

    refute Launchpad.any_provider_ready?(settled)
    refute Launchpad.discovery_loading?(settled)
    refute Launchpad.send_ready?(settled)

    assert Launchpad.unavailable_reason(settled) =~
             "Could not prepare available models."

    assert settled.workspace.launchpad.composer_text == "Populated creds build fail"
    refute settled.workspace.launchpad.pending_submit?
  end

  test "unconfigured cold Send surfaces terminal discovery failure instead of /model prompt even when an extension provider is ready",
       ctx do
    ext_id = "ext-ready-fallback-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: ext_id,
               source: ext_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Ready Extension"
             )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    {:ok, _} = Options.set(:agent_provider, :native)
    {:ok, _} = Options.set(:agent_model, nil)
    {discovery_pid, build_ref, _apple_ref} = hold_shared_cold_discovery(apple_ready?: false)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Terminal error with ext"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    send(discovery_pid, {:DOWN, build_ref, :process, self(), :killed})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert Launchpad.any_provider_ready?(settled)
    assert settled.workspace.launchpad.composer_text == "Terminal error with ext"
    refute settled.workspace.launchpad.pending_submit?

    assert settled.shell_runtime.state.notice.message =~
             "Could not prepare available models."

    assert settled.conversations == %{}
  end

  test "apple_unavailable clears stale :shared_configured Apple selection and keeps Send pending until replacement probe finishes",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    test_pid = self()
    {:ok, _} = Options.set(:agent_model, "apple:system")
    empty_snapshot = MingaAgent.Credentials.Snapshot.new(%{}, nil)

    apple_candidates =
      MingaAgent.ModelResolver.candidates(
        apple_discovery: {:ok, 4096},
        credential_snapshot: empty_snapshot,
        models: [],
        providers: []
      )

    {:ok, apple_sel} =
      MingaAgent.ModelResolver.resolve(
        "apple:system",
        apple_discovery: {:ok, 4096},
        credential_snapshot: empty_snapshot,
        models: [],
        providers: []
      )

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    apple_fn = fn ->
      send(test_pid, {:apple_probe_worker, self()})

      receive do
        {:release_apple, result} -> result
      end
    end

    build_ref = make_ref()

    seed_route_version =
      :sys.replace_state(discovery_pid, fn state ->
        context = Map.fetch!(state.contexts, :shared)
        version = {context.generation, 1, context.version}
        versions = {context.version, context.oauth_version, context.api_version}

        updated_context = %{
          context
          | opts: [resolver_opts: [apple_availability_fn: apple_fn, models: [], providers: []]],
            snapshot: empty_snapshot,
            apple: {:ok, 4096},
            ready?: false,
            refreshed: System.monotonic_time(:millisecond)
        }

        :ets.insert(
          MingaAgent.ModelDiscovery,
          {:shared_credentials, context.generation, versions, empty_snapshot}
        )

        %{
          state
          | contexts: Map.put(state.contexts, :shared, updated_context),
            jobs: Map.put(state.jobs, build_ref, {:shared, :build, version})
        }
      end)
      |> then(fn state ->
        MingaAgent.InferenceRouteRegistry.revision_value(
          Map.fetch!(state.contexts, :shared).route_revision
        )
      end)

    send(
      discovery_pid,
      {build_ref,
       {apple_candidates, nil, seed_route_version, %{}, {"apple:system", {:ok, apple_sel}}}}
    )

    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    assert home_empty_state(editor_state(editor)).provider_status == :connected
    assert home_empty_state(editor_state(editor)).model_label =~ "Apple Intelligence"

    MingaAgent.ModelDiscovery.apple_unavailable(self())
    assert_receive {:apple_probe_worker, probe_pid}
    _ = Call.state(discovery_pid)

    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_configured("apple:system")
    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert MingaAgent.ModelDiscovery.shared_loading?()

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Apple unavailable draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    waiting = editor_state(editor)
    assert waiting.workspace.launchpad.pending_submit?
    assert Launchpad.discovery_loading?(waiting)
    assert waiting.shell_runtime.state.modal == :none
    assert waiting.conversations == %{}

    send(probe_pid, {:release_apple, {:error, :disabled}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    refute Launchpad.discovery_loading?(settled)
    refute settled.workspace.launchpad.pending_submit?
    assert settled.workspace.launchpad.composer_text == "Apple unavailable draft"
    assert settled.shell_runtime.state.notice.message =~ "Apple Intelligence is disabled"

    assert {:ok, {:error, _reason}} =
             MingaAgent.ModelDiscovery.cached_shared_configured("apple:system")

    assert settled.conversations == %{}
  end

  test "signed-in Codex account keeps shared discovery :loading while :codex inventory loads and settles on :connected empty-label prompt",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    {:ok, _} = Options.set(:agent_model, nil)

    oauth_dir = Minga.Test.TempDir.create!()
    oauth_path = Path.join(oauth_dir, "oauth.json")
    oauth = MingaAgent.ModelSelection.Credential.OAuth.new("codex-home-acct", oauth_path)
    oauth_snapshot = MingaAgent.Credentials.Snapshot.new(%{}, oauth)

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    codex_ref = make_ref()

    expected_oauth_rev =
      :sys.replace_state(discovery_pid, fn state ->
        context = Map.fetch!(state.contexts, :shared)
        versions = {context.version, context.oauth_version, context.api_version}
        codex_version = {context.generation, 2, context.oauth_version}

        codex_model = %{
          native_test_model("gpt-5.4", "GPT 5.4", [])
          | execution: %{
              text: %{
                supported: true,
                family: "openai_codex_responses",
                wire_protocol: "openai_codex_responses",
                transport: "http",
                provider_model_id: "gpt-5.4",
                base_url: "https://chatgpt.com/backend-api/codex",
                path: "/responses"
              }
            }
        }

        updated_context = %{
          context
          | opts: [
              resolver_opts: [
                codex_fetch_fn: fn _, _ -> {:error, :not_loaded} end,
                models: [codex_model],
                providers: [
                  %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
                ]
              ]
            ],
            snapshot: oauth_snapshot,
            oauth_ref: oauth,
            codex: {:error, :not_loaded},
            apple: {:error, :unsupported},
            candidates: [],
            configured: nil,
            notice: nil,
            ready?: true,
            refreshed: System.monotonic_time(:millisecond)
        }

        :ets.insert(
          MingaAgent.ModelDiscovery,
          {:shared_credentials, context.generation, versions, oauth_snapshot}
        )

        :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

        %{
          state
          | contexts: Map.put(state.contexts, :shared, updated_context),
            jobs: Map.put(state.jobs, codex_ref, {:shared, :codex, codex_version})
        }
      end)
      |> then(fn state ->
        {_, oauth_rev} = Map.fetch!(state.contexts, :shared).file_revisions
        oauth_rev
      end)

    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert MingaAgent.ModelDiscovery.shared_loading?()

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    loading_state = editor_state(editor)
    assert home_empty_state(loading_state).provider_status == :installing
    assert Launchpad.discovery_loading?(loading_state)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Codex loading draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    waiting = editor_state(editor)
    assert waiting.workspace.launchpad.pending_submit?
    assert waiting.shell_runtime.state.modal == :none
    assert waiting.conversations == %{}

    inventory =
      MingaAgent.CodexModels.from_response(oauth, %{
        "models" => [%{"slug" => "gpt-5.4", "visibility" => "list"}]
      })

    send(discovery_pid, {codex_ref, {:inventory, inventory, expected_oauth_rev}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    assert [{:shared_status, :ready}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    refute Launchpad.discovery_loading?(settled)
    refute Launchpad.send_ready?(settled)
    assert Launchpad.any_provider_ready?(settled)

    settled_empty = home_empty_state(settled)
    assert settled_empty.provider_status == :connected
    assert settled_empty.model_label == ""
    assert settled.workspace.launchpad.composer_text == "Codex loading draft"
    refute settled.workspace.launchpad.pending_submit?
    assert settled.shell_runtime.state.notice.message =~ "Codex"
    assert settled.conversations == %{}
  end

  test "stale pre-invalidation :build finishing before replacement :apple probe cannot republish old Apple selection",
       ctx do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    test_pid = self()
    {:ok, _} = Options.set(:agent_model, "apple:system")
    empty_snapshot = MingaAgent.Credentials.Snapshot.new(%{}, nil)

    apple_candidates =
      MingaAgent.ModelResolver.candidates(
        apple_discovery: {:ok, 4096},
        credential_snapshot: empty_snapshot,
        models: [],
        providers: []
      )

    {:ok, apple_sel} =
      MingaAgent.ModelResolver.resolve(
        "apple:system",
        apple_discovery: {:ok, 4096},
        credential_snapshot: empty_snapshot,
        models: [],
        providers: []
      )

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    apple_fn = fn ->
      send(test_pid, {:apple_probe_worker, self()})

      receive do
        {:release_apple, result} -> result
      end
    end

    seed_build_ref = make_ref()
    old_build_ref = make_ref()

    seed_route_version =
      :sys.replace_state(discovery_pid, fn state ->
        context = Map.fetch!(state.contexts, :shared)
        version = {context.generation, 1, context.version}
        versions = {context.version, context.oauth_version, context.api_version}

        updated_context = %{
          context
          | opts: [resolver_opts: [apple_availability_fn: apple_fn, models: [], providers: []]],
            snapshot: empty_snapshot,
            apple: {:ok, 4096},
            ready?: false,
            refreshed: System.monotonic_time(:millisecond)
        }

        :ets.insert(
          MingaAgent.ModelDiscovery,
          {:shared_credentials, context.generation, versions, empty_snapshot}
        )

        %{
          state
          | contexts: Map.put(state.contexts, :shared, updated_context),
            jobs: Map.put(state.jobs, seed_build_ref, {:shared, :build, version})
        }
      end)
      |> then(fn state ->
        MingaAgent.InferenceRouteRegistry.revision_value(
          Map.fetch!(state.contexts, :shared).route_revision
        )
      end)

    send(
      discovery_pid,
      {seed_build_ref,
       {apple_candidates, nil, seed_route_version, %{}, {"apple:system", {:ok, apple_sel}}}}
    )

    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()

    # Start a pre-invalidation :build job before calling apple_unavailable.
    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      version = {context.generation, 1, context.version}

      updated_context = %{
        context
        | build_apple_version: context.apple_version,
          build_route_version: seed_route_version
      }

      %{
        state
        | contexts: Map.put(state.contexts, :shared, updated_context),
          jobs: Map.put(state.jobs, old_build_ref, {:shared, :build, version})
      }
    end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    MingaAgent.ModelDiscovery.apple_unavailable(self())
    assert_receive {:apple_probe_worker, probe_pid}
    _ = Call.state(discovery_pid)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Stale build Apple draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(editor).workspace.launchpad.pending_submit?

    # Now finish the stale pre-invalidation :build while the replacement :apple probe is still running.
    send(
      discovery_pid,
      {old_build_ref,
       {apple_candidates, nil, seed_route_version, %{}, {"apple:system", {:ok, apple_sel}}}}
    )

    Minga.Test.HandledObserver.await_any([discovery_pid], fn ->
      state = Call.state(discovery_pid)

      not Enum.any?(state.jobs, fn {_ref, {k, op, _}} ->
        k == :shared and op == :build
      end)
    end)

    assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_configured("apple:system")
    assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
    assert MingaAgent.ModelDiscovery.shared_loading?()

    still_waiting = editor_state(editor)
    assert still_waiting.workspace.launchpad.pending_submit?
    assert Launchpad.discovery_loading?(still_waiting)
    assert still_waiting.conversations == %{}

    # Finish replacement probe as disabled: Home settles with notice and preserved draft.
    send(probe_pid, {:release_apple, {:error, :disabled}})

    wait_until(editor, fn st ->
      match?(
        {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}},
        st.shell_runtime.state.modal
      )
    end)

    settled = editor_state(editor)
    refute Launchpad.discovery_loading?(settled)
    refute settled.workspace.launchpad.pending_submit?
    assert settled.workspace.launchpad.composer_text == "Stale build Apple draft"
    assert settled.shell_runtime.state.notice.message =~ "Apple Intelligence is disabled"
    assert settled.conversations == %{}
  end

  for mode <- [:qualified_name, :saved_id] do
    test "configured Codex model (#{mode}) stays pending while :codex inventory loads and rejects unoffered models",
         ctx do
      {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
      on_exit(terminate_shared)

      assert {:ok, :ready} = MingaAgent.ModelCatalog.load()

      oauth_dir = Minga.Test.TempDir.create!()
      oauth_path = Path.join(oauth_dir, "oauth.json")

      assert :ok =
               MingaAgent.OAuth.write_oauth_file(
                 %{
                   access: "fixture-access",
                   refresh: "fixture-refresh",
                   account_id: "codex-cfg-acct",
                   expires: System.system_time(:millisecond) + 60_000
                 },
                 oauth_path
               )

      oauth = MingaAgent.ModelSelection.Credential.OAuth.new("codex-cfg-acct", oauth_path)
      oauth_snapshot = MingaAgent.Credentials.Snapshot.new(%{}, oauth)

      codex_model = %{
        native_test_model("gpt-5.4", "GPT 5.4", [])
        | execution: %{
            text: %{
              supported: true,
              family: "openai_codex_responses",
              wire_protocol: "openai_codex_responses",
              transport: "http",
              provider_model_id: "gpt-5.4",
              base_url: "https://chatgpt.com/backend-api/codex",
              path: "/responses"
            }
          }
      }

      other_codex_model = %{
        native_test_model("gpt-5.3-codex", "GPT 5.3 Codex", [])
        | execution: %{
            text: %{
              supported: true,
              family: "openai_codex_responses",
              wire_protocol: "openai_codex_responses",
              transport: "http",
              provider_model_id: "gpt-5.3-codex",
              base_url: "https://chatgpt.com/backend-api/codex",
              path: "/responses"
            }
          }
      }

      resolver_opts = [
        codex_fetch_fn: fn _, _ -> {:error, :not_loaded} end,
        models: [codex_model, other_codex_model],
        providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
      ]

      {:ok, target_selection} =
        MingaAgent.ModelResolver.resolve(
          "openai_codex:gpt-5.4",
          Keyword.merge(resolver_opts,
            credential_snapshot: oauth_snapshot,
            candidate_resolution: true
          )
        )

      saved_id = MingaAgent.ModelSelection.id(target_selection)
      assert String.starts_with?(saved_id, "ms2_")

      configured_spec =
        case unquote(mode) do
          :qualified_name -> "openai_codex:gpt-5.4"
          :saved_id -> saved_id
        end

      :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
      assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
      discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

      codex_ref = make_ref()

      expected_oauth_rev =
        :sys.replace_state(discovery_pid, fn state ->
          context = Map.fetch!(state.contexts, :shared)
          codex_version = {context.generation, 2, context.oauth_version}
          versions = {context.version, context.oauth_version, context.api_version}

          updated_context = %{
            context
            | opts: [resolver_opts: resolver_opts],
              snapshot: oauth_snapshot,
              oauth_ref: oauth,
              codex: {:error, :not_loaded},
              apple: {:error, :unsupported},
              candidates: [],
              configured: nil,
              notice: nil,
              ready?: true,
              refreshed: System.monotonic_time(:millisecond)
          }

          :ets.insert(
            MingaAgent.ModelDiscovery,
            {:shared_credentials, context.generation, versions, oauth_snapshot}
          )

          :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
          :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

          %{
            state
            | contexts: Map.put(state.contexts, :shared, updated_context),
              jobs: Map.put(state.jobs, codex_ref, {:shared, :codex, codex_version})
          }
        end)
        |> then(fn state ->
          {_, oauth_rev} = Map.fetch!(state.contexts, :shared).file_revisions
          oauth_rev
        end)

      # Trigger a real :build while :codex is still loading: configured must stay pending (:unavailable).
      {:ok, _} = Options.set(:agent_model, configured_spec)

      Minga.Test.HandledObserver.await_any([discovery_pid], fn ->
        state = Call.state(discovery_pid)
        ctx_shared = Map.fetch!(state.contexts, :shared)

        ctx_shared.ready? and
          not Enum.any?(state.jobs, fn {_ref, {k, op, _}} -> k == :shared and op == :build end)
      end)

      assert :unavailable = MingaAgent.ModelDiscovery.cached_shared_configured(configured_spec)
      assert [{:shared_status, :loading}] = :ets.lookup(MingaAgent.ModelDiscovery, :shared_status)
      assert MingaAgent.ModelDiscovery.shared_loading?()

      editor =
        open_home(ctx,
          events_registry: Minga.Events.default_registry(),
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [],
          agent_session_manager: self()
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Codex configured draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      waiting = editor_state(editor)
      assert waiting.workspace.launchpad.pending_submit?
      assert Launchpad.discovery_loading?(waiting)
      assert waiting.conversations == %{}
      refute_receive {:"$gen_call", _from, {:start_session, _}}, 50

      # Settle :codex with an inventory that does NOT offer gpt-5.4.
      inventory =
        MingaAgent.CodexModels.from_response(oauth, %{
          "models" => [%{"slug" => "gpt-5.3-codex", "visibility" => "list"}]
        })

      send(discovery_pid, {codex_ref, {:inventory, inventory, expected_oauth_rev}})

      wait_until(editor, fn st ->
        match?(
          {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}},
          st.shell_runtime.state.modal
        )
      end)

      await_picker_fetch(editor)

      settled = editor_state(editor)
      refute Launchpad.discovery_loading?(settled)
      refute Launchpad.send_ready?(settled)
      refute settled.workspace.launchpad.pending_submit?
      assert settled.workspace.launchpad.composer_text == "Codex configured draft"
      assert settled.conversations == %{}
      refute_receive {:"$gen_call", _from, {:start_session, _}}, 50

      assert {:ok, {:error, _reason}} =
               MingaAgent.ModelDiscovery.cached_shared_configured(configured_spec)

      expected_notice =
        case unquote(mode) do
          :qualified_name -> "does not offer"
          :saved_id -> "no longer available"
        end

      assert settled.shell_runtime.state.notice.message =~ expected_notice
    end
  end

  defmodule ProviderOnlyRejectsModel do
    @moduledoc false
    @behaviour MingaAgent.Provider

    @impl true
    def start_link(opts) do
      if owner = Keyword.get(opts, :owner) do
        send(owner, {:provider_only_started_with_opts, opts})
      end

      if Keyword.has_key?(opts, :model) do
        {:error, {:unexpected_model, Keyword.get(opts, :model)}}
      else
        opts =
          Keyword.put_new_lazy(opts, :owner, fn -> Keyword.get(opts, :subscriber) || self() end)

        Minga.Test.ScriptedProvider.start_link(opts)
      end
    end

    @impl true
    defdelegate send_prompt(pid, request), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate abort(pid, request_id), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate new_session(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_state(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_available_models(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_commands(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate set_thinking_level(pid, level), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate cycle_thinking_level(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate cycle_model(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate set_model(pid, model), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate working_folder(pid), to: Minga.Test.ScriptedProvider
  end

  defmodule ExplicitModelScriptedProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider

    @impl true
    def start_link(opts) do
      opts =
        Keyword.put_new_lazy(opts, :owner, fn -> Keyword.get(opts, :subscriber) || self() end)

      Minga.Test.ScriptedProvider.start_link(opts)
    end

    @impl true
    defdelegate send_prompt(pid, request), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate abort(pid, request_id), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate new_session(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_state(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_available_models(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate get_commands(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate set_thinking_level(pid, level), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate cycle_thinking_level(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate cycle_model(pid), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate set_model(pid, model), to: Minga.Test.ScriptedProvider

    @impl true
    defdelegate working_folder(pid), to: Minga.Test.ScriptedProvider
  end

  test "provider-only choice on Home omits :model and :model_name on startup even when :agent_model is set",
       ctx do
    prev_model = Options.get(:agent_model)
    ext_id = "ext-provider-only-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "Provider Only Ext"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_model, prev_model)
      MingaAgent.ProviderRegistry.unregister_source(ext_source)
    end)

    {:ok, _} = Options.set(:agent_model, "anthropic:claude-sonnet-4-20250514")

    editor =
      open_home(ctx,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          owner: self(),
          script: [
            {:event, %MingaAgent.Event.TextDelta{delta: "Provider-only reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)

    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {provider_idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Provider Only Ext"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, provider_idx}}}
    )

    assert editor_state(editor).shell_runtime.state.modal == :none

    assert editor_state(editor).workspace.launchpad.model_choice ==
             {:provider, ext_id, "Provider Only Ext"}

    assert [provider_id: ^ext_id, provider_label: "Provider Only Ext"] =
             MingaEditor.Commands.Launchpad.selected_model_opts(editor_state(editor))

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Hello provider only"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:provider_only_started_with_opts, started_provider_opts}
    refute Keyword.has_key?(started_provider_opts, :model)

    wait_until(editor, fn st ->
      with id when is_binary(id) <- MingaEditor.State.Conversations.focused_id(st),
           {:ok, %{session: session}} when is_pid(session) <-
             MingaEditor.State.Conversations.fetch(st, id) do
        MingaAgent.Session.messages(session) != []
      else
        _ -> false
      end
    end)

    assert editor_state(editor).workspace.launchpad.composer_text == ""
  end

  test "provider-only chat persists provider-default intent and keeps :model absent on save/restore" do
    ext_id = "ext-provider-restore-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}
    store_dir = Path.join(Minga.Test.TempDir.create!(), "session-store")

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "Provider Restore Ext"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    session =
      start_supervised!(
        {MingaAgent.Session,
         provider_id: ext_id,
         model_name: nil,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [
           owner: self(),
           script: [
             {:event, %MingaAgent.Event.AgentStart{}},
             {:event, %MingaAgent.Event.TextDelta{delta: "Saved provider-only reply"}},
             {:event, %MingaAgent.Event.AgentEnd{}}
           ]
         ]},
        id: :provider_only_save_session
      )

    assert_receive {:provider_only_started_with_opts, initial_opts}
    refute Keyword.has_key?(initial_opts, :model)

    :ok = MingaAgent.Session.subscribe(session)
    assert :ok = MingaAgent.Session.send_prompt(session, "Save provider default")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    saved_id = MingaAgent.Session.editor_snapshot(session).connection.target.session_id

    assert {:ok, loaded_data} = MingaAgent.SessionStore.load(saved_id, store_dir)

    assert loaded_data.selection_intent == %{
             "provider" => ext_id,
             "provider_default" => true
           }

    :ok = stop_supervised(:provider_only_save_session)

    restored =
      start_supervised!(
        {MingaAgent.Session,
         provider: MingaAgent.Providers.Native,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [owner: self()]},
        id: :provider_only_restore_session
      )

    assert :ok = MingaAgent.Session.load_session(restored, saved_id)
    restored_state = :sys.get_state(restored)
    assert restored_state.provider.id == ext_id
    refute Keyword.has_key?(restored_state.provider.opts, :model)

    restored_conn = MingaAgent.Session.editor_snapshot(restored).connection
    assert restored_conn.provider_id == ext_id
    assert restored_conn.provider_display_name == "Provider Restore Ext"
    assert restored_conn.provider_model_name == "Provider Restore Ext"
  end

  test "legacy provider-default records with display-label selection_intent restore without :model while real model IDs stay explicit" do
    ext_id = "ext-legacy-restore-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}
    explicit_id = "ext-explicit-restore-#{System.unique_integer([:positive])}"
    explicit_source = {:extension, String.to_atom(explicit_id)}
    store_dir = Path.join(Minga.Test.TempDir.create!(), "session-store")

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "Provider Restore Ext"
      )

    {:ok, explicit_reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: explicit_id,
        source: explicit_source,
        module: ExplicitModelScriptedProvider,
        display_name: "Explicit Model Ext"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
    :ok = MingaAgent.ProviderRegistry.report_status(explicit_reporter, {:ready, "signed in"})

    on_exit(fn ->
      MingaAgent.ProviderRegistry.unregister_source(ext_source)
      MingaAgent.ProviderRegistry.unregister_source(explicit_source)
    end)

    for {record_id, saved_label} <- [
          {"legacy-current-label", "Provider Restore Ext"},
          {"legacy-prior-label", "Old Display Label"}
        ] do
      assert :ok =
               MingaAgent.SessionStore.save(
                 %{
                   id: record_id,
                   timestamp: "2026-09-16T00:00:00Z",
                   model_name: saved_label,
                   provider_name: saved_label,
                   provider_id: ext_id,
                   model_selection: nil,
                   selection_intent: %{"model" => saved_label},
                   messages: [{:user, "legacy provider-default prompt"}],
                   continuation: MingaAgent.Session.Continuation.new(),
                   usage: %MingaAgent.TurnUsage{}
                 },
                 store_dir
               )

      restored =
        start_supervised!(
          {MingaAgent.Session,
           provider: MingaAgent.Providers.Native,
           persist?: true,
           session_store_dir: store_dir,
           hooks_enabled?: false,
           provider_opts: [owner: self()]},
          id: {:legacy_restore, record_id}
        )

      assert :ok = MingaAgent.Session.load_session(restored, record_id)
      restored_state = :sys.get_state(restored)
      assert restored_state.provider.id == ext_id
      refute Keyword.has_key?(restored_state.provider.opts, :model)
      stop_supervised!({:legacy_restore, record_id})
    end

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: "legacy-explicit-model",
                 timestamp: "2026-09-16T00:00:00Z",
                 model_name: "explicit-model-1",
                 provider_name: "Explicit Model Ext",
                 provider_id: explicit_id,
                 model_selection: nil,
                 selection_intent: %{"model" => "explicit-model-1"},
                 messages: [{:user, "legacy explicit prompt"}],
                 continuation: MingaAgent.Session.Continuation.new(),
                 usage: %MingaAgent.TurnUsage{}
               },
               store_dir
             )

    explicit_restored =
      start_supervised!(
        {MingaAgent.Session,
         provider: MingaAgent.Providers.Native,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [owner: self()]},
        id: :legacy_explicit_restore
      )

    assert :ok = MingaAgent.Session.load_session(explicit_restored, "legacy-explicit-model")
    assert :sys.get_state(explicit_restored).provider.opts[:model] == "explicit-model-1"
    stop_supervised!(:legacy_explicit_restore)

    # New explicit-model save records provider_default: false so even a model ID matching the
    # provider's display label stays explicit across save/restore.
    same_name_session =
      start_supervised!(
        {MingaAgent.Session,
         provider_id: explicit_id,
         model_name: "Explicit Model Ext",
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [
           owner: self(),
           script: [
             {:event, %MingaAgent.Event.AgentStart{}},
             {:event, %MingaAgent.Event.TextDelta{delta: "Explicit reply"}},
             {:event, %MingaAgent.Event.AgentEnd{}}
           ]
         ]},
        id: :new_explicit_same_name_session
      )

    :ok = MingaAgent.Session.subscribe(same_name_session)
    assert :ok = MingaAgent.Session.send_prompt(same_name_session, "Save explicit model")
    assert_receive {:agent_event, ^same_name_session, {:status_changed, :idle}}

    explicit_saved_id =
      MingaAgent.Session.editor_snapshot(same_name_session).connection.target.session_id

    assert {:ok, explicit_loaded} = MingaAgent.SessionStore.load(explicit_saved_id, store_dir)

    assert explicit_loaded.selection_intent == %{
             "model" => "Explicit Model Ext",
             "provider_default" => false
           }

    stop_supervised!(:new_explicit_same_name_session)

    same_name_restored =
      start_supervised!(
        {MingaAgent.Session,
         provider: MingaAgent.Providers.Native,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [owner: self()]},
        id: :new_explicit_same_name_restored
      )

    assert :ok = MingaAgent.Session.load_session(same_name_restored, explicit_saved_id)
    assert :sys.get_state(same_name_restored).provider.opts[:model] == "Explicit Model Ext"
  end

  test "explicit provider going unavailable between Home Submit and Session startup refuses start and recovers draft with remedy",
       ctx do
    ext_id = "ext-race-unavailable-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "Race Ext"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [owner: self()]
      )

    Call.replace_state(editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(st, {:provider, ext_id, "Race Ext"})
    end)

    assert Launchpad.send_ready?(editor_state(editor))
    draft = "Race draft preserved"
    request = hold_home_start(editor, draft)

    :ok =
      MingaAgent.ProviderRegistry.report_status(
        reporter,
        {:unavailable, :not_logged_in, "Sign in to Race Ext."}
      )

    release_home_start(request)

    assert_home_start_refused(editor, draft, "Sign in to Race Ext.")
    refute_received {:provider_only_started_with_opts, _}
  end

  test "New Chat from Home reports unavailability instead of silently falling back to global provider when explicit choice is offline",
       ctx do
    global_ext = "ext-global-newchat-#{System.unique_integer([:positive])}"
    chosen_ext = "ext-chosen-newchat-#{System.unique_integer([:positive])}"
    global_source = {:extension, String.to_atom(global_ext)}
    chosen_source = {:extension, String.to_atom(chosen_ext)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: global_ext,
               source: global_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Global NewChat Ext"
             )

    {:ok, chosen_reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: chosen_ext,
        source: chosen_source,
        module: Minga.Test.ScriptedProvider,
        display_name: "Chosen NewChat Ext"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(chosen_reporter, {:ready, "signed in"})
    prev_provider = Options.get(:agent_provider)

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_provider, prev_provider)
      MingaAgent.ProviderRegistry.unregister_source(global_source)
      MingaAgent.ProviderRegistry.unregister_source(chosen_source)
    end)

    {:ok, _} = Options.set(:agent_provider, global_ext)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: nil,
        agent_session_manager: self()
      )

    chosen_choice = {:provider, chosen_ext, "Chosen NewChat Ext"}

    Call.replace_state(editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(st, chosen_choice)
    end)

    assert Launchpad.send_ready?(editor_state(editor))

    # Take the explicitly selected Home provider offline while the global provider stays ready.
    :ok =
      MingaAgent.ProviderRegistry.report_status(
        chosen_reporter,
        {:unavailable, :not_logged_in, "Sign in to Chosen NewChat Ext."}
      )

    wait_until(editor, fn st ->
      not Launchpad.send_ready?(st)
    end)

    Call.replace_state(editor.editor, &MingaEditor.Commands.Agent.new_agent_session/1)

    refute_receive {:"$gen_call", _from, {:start_session, _}}, 50
    offline_state = editor_state(editor)
    assert offline_state.conversations == %{}
    assert offline_state.workspace.launchpad.model_choice == chosen_choice
    assert offline_state.shell_runtime.state.notice.message =~ "Sign in to Chosen NewChat Ext."

    # Without an explicit Home choice, New Chat falls back to the global provider.
    Call.replace_state(editor.editor, fn st ->
      st
      |> MingaEditor.Commands.Launchpad.select_model(nil)
      |> MingaEditor.Commands.Agent.new_agent_session()
    end)

    assert_receive {:"$gen_call", _from, {:start_session, global_opts}}
    assert Keyword.get(global_opts, :provider_id) == global_ext
  end

  test "Home model picker coalesces discovery and provider updates while loading and while a child picker is open",
       ctx do
    {:ok, _} = Options.set(:agent_model, nil)
    {discovery_pid, build_ref, apple_ref} = hold_shared_cold_discovery(apple_ready?: true)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    # 1. Open Home picker while shared discovery is still loading.
    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})

    wait_until(editor, fn st ->
      match?(
        {:picker,
         %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource, load_status: :loading}}},
        st.shell_runtime.state.modal
      )
    end)

    # A provider registration event arrives while the Home picker fetch is :loading.
    loading_ext = "ext-loading-#{System.unique_integer([:positive])}"
    loading_source = {:extension, String.to_atom(loading_ext)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: loading_ext,
               source: loading_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Arrived While Loading"
             )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(loading_source) end)

    wait_until(editor, fn st ->
      case st.shell_runtime.state.modal do
        {:picker, %{picker_ui: %{context: %{rows: :route_changed}}}} -> true
        _other -> false
      end
    end)

    # Let the initial build finish with zero models, then settle Apple while async_fetch completes.
    route_ver =
      MingaAgent.InferenceRouteRegistry.revision_value(
        Map.fetch!(Call.state(discovery_pid).contexts, :shared).route_revision
      )

    send(discovery_pid, {build_ref, {[], nil, route_ver, %{}, nil}})
    send(discovery_pid, {apple_ref, {:ok, 4096}})

    wait_until(editor, fn st ->
      case st.shell_runtime.state.modal do
        {:picker,
         %{
           picker_ui: %{
             source: MingaEditor.UI.Picker.AgentModelSource,
             load_status: :ready,
             context: %{rows: :current},
             activation_offer: offer
           }
         }} ->
          labels = Enum.map(offer.items, fn {_idx, _id, item} -> item.label end)

          "Arrived While Loading" in labels and
            Enum.any?(labels, &(&1 =~ "Apple Intelligence"))

        _other ->
          false
      end
    end)

    # 2. Open the child "Connect another provider…" picker, then fire updates while it is open.
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {connect_idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Connect another provider…"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, connect_idx}}}
    )

    wait_until(editor, fn st ->
      match?(
        {:picker,
         %{
           picker_ui: %{
             source: MingaEditor.UI.Picker.AgentConnectionSource,
             parent: %{source: MingaEditor.UI.Picker.AgentModelSource}
           }
         }},
        st.shell_runtime.state.modal
      )
    end)

    child_ext = "ext-child-#{System.unique_integer([:positive])}"
    child_source = {:extension, String.to_atom(child_ext)}

    assert :ok =
             MingaAgent.ProviderRegistry.register(
               id: child_ext,
               source: child_source,
               module: Minga.Test.ScriptedProvider,
               display_name: "Arrived Behind Child"
             )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(child_source) end)

    wait_until(editor, fn st ->
      case st.shell_runtime.state.modal do
        {:picker, %{picker_ui: %{parent: %{context: %{rows: :route_changed}}}}} -> true
        _other -> false
      end
    end)

    # Escape returns to Home's parent model picker and relists so the new provider appears.
    send(editor.editor, {:minga_input, {:key_press, 27, 0}})

    wait_until(editor, fn st ->
      case st.shell_runtime.state.modal do
        {:picker,
         %{
           picker_ui: %{
             source: MingaEditor.UI.Picker.AgentModelSource,
             parent: nil,
             load_status: :ready,
             context: %{rows: :current},
             activation_offer: offer
           }
         }} ->
          Enum.any?(offer.items, fn {_idx, _id, item} ->
            item.label == "Arrived Behind Child"
          end)

        _other ->
          false
      end
    end)
  end

  defp await_shared_build_ready(discovery_pid) do
    state = Call.state(discovery_pid)
    ctx_shared = Map.fetch!(state.contexts, :shared)

    if ctx_shared.ready? and
         not Enum.any?(state.jobs, fn {_ref, {k, op, _}} -> k == :shared and op == :build end) do
      :ok
    else
      assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}
      await_shared_build_ready(discovery_pid)
    end
  end

  defp hold_shared_cold_discovery(opts) do
    {_credentials_path, terminate_shared} = setup_clean_shared_discovery()
    on_exit(terminate_shared)

    :ok = MingaAgent.ModelDiscovery.register(self(), nil, [])
    assert {:ok, _candidates, _notice, _token} = MingaAgent.ModelDiscovery.await_shared()
    discovery_pid = GenServer.whereis(MingaAgent.ModelDiscovery)

    build_ref = make_ref()
    apple_pending? = Keyword.get(opts, :apple_ready?, false)
    apple_ref = if apple_pending?, do: make_ref(), else: nil

    :sys.replace_state(discovery_pid, fn state ->
      context = Map.fetch!(state.contexts, :shared)
      build_version = {context.generation, 1, context.version}
      apple_version = {context.generation, 4, context.apple_version}
      :ets.delete(MingaAgent.ModelDiscovery, :shared)
      :ets.delete(MingaAgent.ModelDiscovery, :shared_configured)
      :ets.insert(MingaAgent.ModelDiscovery, {:shared_status, :loading})

      updated_context = %{
        context
        | candidates: [],
          configured: nil,
          notice: nil,
          ready?: false,
          apple: if(apple_pending?, do: nil, else: {:error, :unsupported})
      }

      jobs = Map.put(state.jobs, build_ref, {:shared, :build, build_version})

      jobs =
        if apple_pending?,
          do: Map.put(jobs, apple_ref, {:shared, :apple, apple_version}),
          else: jobs

      %{state | contexts: Map.put(state.contexts, :shared, updated_context), jobs: jobs}
    end)

    {discovery_pid, build_ref, apple_ref}
  end

  defp setup_clean_shared_discovery do
    terminate_shared = fn ->
      case Process.whereis(MingaAgent.ModelDiscovery) do
        pid when is_pid(pid) ->
          _ = DynamicSupervisor.terminate_child(MingaAgent.ModelDiscovery.Supervisor, pid)
          :ok

        nil ->
          :ok
      end
    end

    terminate_shared.()

    prev_model = Options.get(:agent_model)
    prev_thinking = Options.get(:agent_thinking_level)
    credentials_path = MingaAgent.Credentials.credentials_path([])
    had_credentials? = File.exists?(credentials_path)
    prev_credentials = if had_credentials?, do: File.read!(credentials_path), else: nil

    cleanup = fn ->
      {:ok, _} = Options.set(:agent_model, prev_model)
      {:ok, _} = Options.set(:agent_thinking_level, prev_thinking)

      if had_credentials? do
        File.write!(credentials_path, prev_credentials)
      else
        File.rm(credentials_path)
      end

      terminate_shared.()
    end

    {credentials_path, cleanup}
  end

  defp await_shared_configured(model_spec, effort) do
    case MingaAgent.ModelDiscovery.cached_shared_configured(model_spec) do
      {:ok, {:ok, %{policy: %{reasoning: %{effort: ^effort}}}}} = result ->
        result

      _waiting ->
        assert_receive {:minga_event, :agent_shared_model_discovery_changed, %{}}
        await_shared_configured(model_spec, effort)
    end
  end

  test "explicit external model removed after selection drops Home readiness, retains draft on Submit, and opens picker",
       ctx do
    ext_id = "ext-model-removed-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ExplicitModelScriptedProvider,
        display_name: "External Catalog"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "old-model", name: "Old Model"},
        %{id: "new-model", name: "New Model"}
      ])

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [owner: self()]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)

    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {old_idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Old Model"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, old_idx}}}
    )

    assert editor_state(editor).workspace.launchpad.model_choice ==
             {:provider_model, ext_id, "old-model", "Old Model"}

    assert Launchpad.send_ready?(editor_state(editor))
    assert home_empty_state(editor_state(editor)).provider_status == :connected

    # Provider replaces its inventory so Old Model is no longer offered.
    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "new-model", name: "New Model"}
      ])

    wait_until(editor, fn st ->
      home_empty_state(st).provider_status == :none and not Launchpad.send_ready?(st)
    end)

    assert Launchpad.unavailable_reason(editor_state(editor)) =~ "Old Model was removed"

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep explicit ext draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    refute_receive {:"$gen_call", _from, {:start_session, _}}, 50
    settled = editor_state(editor)
    assert settled.workspace.launchpad.composer_text == "Keep explicit ext draft"
    assert settled.shell_runtime.state.notice.message =~ "Old Model was removed"
    assert {:picker, %{picker_ui: next_pui}} = settled.shell_runtime.state.modal
    assert next_pui.source == MingaEditor.UI.Picker.AgentModelSource
  end

  test "explicit external model removed between Home Submit and Session startup refuses start and recovers draft",
       ctx do
    ext_id = "ext-model-race-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ExplicitModelScriptedProvider,
        display_name: "External Race Catalog"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "old-model", name: "Old Model"},
        %{id: "new-model", name: "New Model"}
      ])

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [
          owner: self(),
          script: [
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Should not run"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ]
        ]
      )

    Call.replace_state(editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(
        st,
        {:provider_model, ext_id, "old-model", "Old Model"}
      )
    end)

    assert Launchpad.send_ready?(editor_state(editor))
    draft = "Ext startup race draft"
    request = hold_home_start(editor, draft)

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "new-model", name: "New Model"}
      ])

    release_home_start(request)

    assert_home_start_refused(editor, draft, "old-model was removed from External Race Catalog")
    refute_receive {:scripted_provider_prompt, _, _}, 100
  end

  test "contributed route model removed after selection drops Home readiness, retains draft on Submit, and opens picker",
       ctx do
    events = :"route_removed_events_#{System.unique_integer([:positive])}"
    registry = :"route_removed_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    model_a =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "model-a",
        display_name: "Model A",
        reasoning_levels: ["off"]
      )

    model_b =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "model-b",
        display_name: "Model B",
        reasoning_levels: ["off"]
      )

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_removed},
          id: "route_removed",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Removed"
        ],
        config: [models: [model_a, model_b]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

    editor =
      open_home(ctx,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: registry,
            models: [],
            providers: []
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {idx_a, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Model A"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx_a}}}
    )

    assert Launchpad.send_ready?(editor_state(editor))
    assert home_empty_state(editor_state(editor)).provider_status == :connected

    # Replace the route's inventory so Model A is removed while Model B stays ready.
    {:ok, reporter_2} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_removed},
          id: "route_removed",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Removed"
        ],
        config: [models: [model_b]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_2, {:ready, "acct"})

    Call.replace_state(editor.editor, &Launchpad.refresh_readiness/1)

    refute Launchpad.send_ready?(editor_state(editor))
    assert home_empty_state(editor_state(editor)).provider_status == :none
    assert Launchpad.unavailable_reason(editor_state(editor)) =~ "Model A was removed"

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep contributed draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    refute_receive {:"$gen_call", _from, {:start_session, _}}, 50
    settled = editor_state(editor)
    assert settled.workspace.launchpad.composer_text == "Keep contributed draft"
    assert settled.shell_runtime.state.notice.message =~ "Model A was removed"
    assert {:picker, %{picker_ui: next_pui}} = settled.shell_runtime.state.modal
    assert next_pui.source == MingaEditor.UI.Picker.AgentModelSource
  end

  test "contributed route model removed between Home Submit and Session startup refuses start and recovers draft",
       ctx do
    events = :"route_race_events_#{System.unique_integer([:positive])}"
    registry = :"route_race_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    model_a =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "model-a",
        display_name: "Model A",
        reasoning_levels: ["off"]
      )

    model_b =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "model-b",
        display_name: "Model B",
        reasoning_levels: ["off"]
      )

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_race},
          id: "route_race",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Race"
        ],
        config: [models: [model_a, model_b]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

    editor =
      open_home(ctx,
        events_registry: events,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: registry,
            models: [],
            providers: []
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {idx_a, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Model A"
      end)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx_a}}}
    )

    assert Launchpad.send_ready?(editor_state(editor))

    manager_pid = GenServer.whereis(MingaAgent.SessionManager)
    :sys.suspend(manager_pid)

    try do
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0,
           "Contributed startup race draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      wait_until(editor, fn st ->
        is_binary(MingaEditor.State.Conversations.focused_id(st))
      end)

      {:ok, reporter_2} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_race},
            id: "route_race",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route Race"
          ],
          config: [models: [model_b]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_2, {:ready, "acct"})
    after
      :sys.resume(manager_pid)
    end

    wait_until(editor, fn st ->
      MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
        "Contributed startup race draft" and
        is_binary(st.shell_runtime.state.notice.message) and
        st.shell_runtime.state.notice.message =~ "Model A was removed"
    end)

    refute_receive {:fixture_route_request, _, _}, 100
  end

  test "removing base-high while retaining base with thinking level high drops Home readiness and refuses startup",
       ctx do
    ext_id = "ext-suffix-removed-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ExplicitModelScriptedProvider,
        display_name: "Suffix Catalog"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "base-high", name: "Base High"},
        %{id: "base", name: "Base", thinking_levels: ["low", "high"]}
      ])

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [owner: self()]
      )

    Call.replace_state(editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(
        st,
        {:provider_model, ext_id, "base-high", "Base High"}
      )
    end)

    assert Launchpad.send_ready?(editor_state(editor))

    # Removing base-high while keeping base (with thinking level high) must not treat base-high as offered.
    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "base", name: "Base", thinking_levels: ["low", "high"]}
      ])

    wait_until(editor, fn st ->
      home_empty_state(st).provider_status == :none and not Launchpad.send_ready?(st)
    end)

    assert Launchpad.unavailable_reason(editor_state(editor)) =~ "Base High was removed"

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep base-high draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    settled = editor_state(editor)
    refute_received {:"$gen_call", _from, {:start_session, _}}
    assert settled.workspace.launchpad.composer_text == "Keep base-high draft"
    assert settled.shell_runtime.state.notice.message =~ "Base High was removed"

    # Also verify startup refusal when base-high is removed between Submit and Session startup.
    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "base-high", name: "Base High"},
        %{id: "base", name: "Base", thinking_levels: ["low", "high"]}
      ])

    wait_until(editor, fn st -> Launchpad.send_ready?(st) end)

    race_editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [owner: self()]
      )

    Call.replace_state(race_editor.editor, fn st ->
      MingaEditor.Commands.Launchpad.select_model(
        st,
        {:provider_model, ext_id, "base-high", "Base High"}
      )
    end)

    assert Launchpad.send_ready?(editor_state(race_editor))
    draft = "Race base-high draft"
    request = hold_home_start(race_editor, draft)

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "base", name: "Base", thinking_levels: ["low", "high"]}
      ])

    release_home_start(request)

    assert_home_start_refused(race_editor, draft, "base-high was removed from Suffix Catalog")
  end

  test "extension configured as default :agent_provider with unrelated Native :agent_model set omits :model on Home Send",
       ctx do
    ext_id = "ext-default-native-model-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "Default Extension"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "ext-model-1", name: "Ext Model 1"}
      ])

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, ext_id)

    {:ok, _} =
      Minga.Config.Options.set(options, :agent_model, "anthropic:claude-sonnet-4-20250514")

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        options_server: options,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          owner: self(),
          script: [
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Extension default reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ]
        ]
      )

    state = editor_state(editor)

    assert {:connected, "Default Extension", ""} =
             Launchpad.home_summary(state, state.workspace.launchpad)

    assert [provider_id: ^ext_id, provider_label: "Default Extension"] =
             MingaEditor.Commands.Launchpad.selected_model_opts(state)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Send extension default"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:provider_only_started_with_opts, started_opts}
    refute Keyword.has_key?(started_opts, :model)
    assert_receive {:scripted_provider_prompt, _provider, "Send extension default"}

    wait_until(editor, fn st ->
      st.workspace.launchpad.composer_text == ""
    end)
  end

  test "extension configured as default :agent_provider uses matching reported :agent_model on Home Send",
       ctx do
    ext_id = "ext-default-matching-model-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ExplicitModelScriptedProvider,
        display_name: "Default Extension"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "ext-model-1", name: "Ext Model 1"}
      ])

    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, ext_id)
    {:ok, _} = Minga.Config.Options.set(options, :agent_model, "ext-model-1")

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    editor =
      open_home(ctx,
        options_server: options,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [owner: self()]
      )

    state = editor_state(editor)

    assert {:connected, "Ext Model 1", ""} =
             Launchpad.home_summary(state, state.workspace.launchpad)

    assert [provider_id: ^ext_id, model_name: "ext-model-1"] =
             MingaEditor.Commands.Launchpad.selected_model_opts(state)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Send matching model"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", _from, {:start_session, started_opts}}
    assert Keyword.get(started_opts, :provider_id) == ext_id
    assert Keyword.get(started_opts, :model_name) == "ext-model-1"
    assert get_in(started_opts, [:provider_opts, :model]) == "ext-model-1"
  end

  test "provider-default chat keeps provider-default intent when a catalog report includes a model matching display_name" do
    ext_id = "ext-mirror-display-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}
    store_dir = Path.join(Minga.Test.TempDir.create!(), "session-store")

    {:ok, reporter} =
      MingaAgent.ProviderRegistry.register_with_reporter(
        id: ext_id,
        source: ext_source,
        module: ProviderOnlyRejectsModel,
        display_name: "MirrorDisplay"
      )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    session =
      start_supervised!(
        {MingaAgent.Session,
         provider_id: ext_id,
         model_name: nil,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         provider_opts: [
           owner: self(),
           script: [
             {:event, %MingaAgent.Event.AgentStart{}},
             {:event, %MingaAgent.Event.TextDelta{delta: "Mirror reply"}},
             {:event, %MingaAgent.Event.AgentEnd{}}
           ]
         ]},
        id: :provider_default_mirror_session
      )

    assert_receive {:provider_only_started_with_opts, initial_opts}
    refute Keyword.has_key?(initial_opts, :model)

    # Catalog report arrives containing a model ID matching spec.display_name.
    :ok =
      MingaAgent.ProviderRegistry.report_models(reporter, [
        %{id: "MirrorDisplay", name: "Mirror Model", thinking_levels: ["low", "high"]}
      ])

    # Synchronize Session mailbox after :agent_provider_status_changed broadcast.
    _state = :sys.get_state(session)

    :ok = MingaAgent.Session.subscribe(session)
    assert :ok = MingaAgent.Session.send_prompt(session, "Keep provider default")
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    session_state = :sys.get_state(session)
    refute Keyword.has_key?(session_state.provider.opts, :model)

    saved_id = MingaAgent.Session.editor_snapshot(session).connection.target.session_id
    assert {:ok, loaded_data} = MingaAgent.SessionStore.load(saved_id, store_dir)

    assert loaded_data.selection_intent == %{
             "provider" => ext_id,
             "provider_default" => true
           }
  end

  for action <- [:removed, :disabled] do
    test "extension provider #{action} between Home Submit and Session creation shows provider-specific StartFailure and retains draft",
         ctx do
      ext_id = "ext-init-#{unquote(action)}-#{System.unique_integer([:positive])}"
      ext_source = {:extension, String.to_atom(ext_id)}

      {:ok, reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(
          id: ext_id,
          source: ext_source,
          module: ProviderOnlyRejectsModel,
          display_name: "Race Init Ext"
        )

      :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
      on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

      editor =
        open_home(ctx,
          events_registry: Minga.Events.default_registry(),
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [owner: self()]
        )

      Call.replace_state(editor.editor, fn st ->
        MingaEditor.Commands.Launchpad.select_model(st, {:provider, ext_id, "Race Init Ext"})
      end)

      assert Launchpad.send_ready?(editor_state(editor))

      manager_pid = GenServer.whereis(MingaAgent.SessionManager)
      :sys.suspend(manager_pid)

      try do
        send(
          editor.editor,
          {:minga_input,
           {:gui_action,
            {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep init race draft"}}}
        )

        send(
          editor.editor,
          {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
        )

        wait_until(editor, fn st ->
          is_binary(MingaEditor.State.Conversations.focused_id(st))
        end)

        case unquote(action) do
          :removed -> MingaAgent.ProviderRegistry.unregister_source(ext_source)
          :disabled -> MingaAgent.ProviderRegistry.disable(ext_id)
        end
      after
        :sys.resume(manager_pid)
      end

      expected_message =
        case unquote(action) do
          :removed -> "Agent provider #{ext_id} is no longer available."
          :disabled -> "Agent provider #{ext_id} is disabled."
        end

      wait_until(editor, fn st ->
        MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
          "Keep init race draft" and
          match?(
            %MingaEditor.Agent.StartFailure{message: ^expected_message},
            MingaEditor.Agent.UIState.start_failure(st.workspace.agent_ui)
          )
      end)

      refute_receive {:provider_only_started_with_opts, _}, 100
    end
  end

  test "contributed route same-ID declaration change between Home Submit and Session.init refuses start via preserved selection and recovers draft",
       ctx do
    events = :"route_decl_events_#{System.unique_integer([:positive])}"
    registry = :"route_decl_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    original_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "same-id-model",
        display_name: "Same ID Model",
        context_window: 128_000,
        reasoning_levels: ["off"]
      )

    changed_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "same-id-model",
        display_name: "Same ID Model",
        context_window: 32_000,
        reasoning_levels: ["off"]
      )

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_decl},
          id: "route_decl",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Decl"
        ],
        config: [models: [original_model]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

    editor =
      open_home(ctx,
        events_registry: events,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: registry,
            models: [],
            providers: []
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Same ID Model"
      end)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
    )

    assert Launchpad.send_ready?(editor_state(editor))

    manager_pid = GenServer.whereis(MingaAgent.SessionManager)
    :sys.suspend(manager_pid)

    try do
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep same-ID draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      wait_until(editor, fn st ->
        is_binary(MingaEditor.State.Conversations.focused_id(st))
      end)

      # Replace the route with the exact same model ID, but a different context_limit declaration.
      {:ok, reporter_2} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_decl},
            id: "route_decl",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route Decl"
          ],
          config: [models: [changed_model]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_2, {:ready, "acct"})
    after
      :sys.resume(manager_pid)
    end

    wait_until(editor, fn st ->
      MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) == "Keep same-ID draft" and
        is_binary(st.shell_runtime.state.notice.message) and
        st.shell_runtime.state.notice.message =~ "declaration changed"
    end)

    refute_receive {:fixture_route_request, _, _}, 100
  end

  test "brand-new Session with initial system message still validates contributed declaration and account before first user turn" do
    events = :"route_first_turn_events_#{System.unique_integer([:positive])}"
    registry = :"route_first_turn_registry_#{System.unique_integer([:positive])}"
    model_id = "first-turn-model-#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    original_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: model_id,
        display_name: "First Turn Model",
        context_window: 128_000,
        reasoning_levels: ["off"]
      )

    changed_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: model_id,
        display_name: "First Turn Model",
        context_window: 16_000,
        reasoning_levels: ["off"]
      )

    {:ok, script} =
      MingaAgent.Test.FixtureInferenceRoute.script(model_id, [{:error, :unexpected_turn}])

    on_exit(fn -> if Process.alive?(script), do: Agent.stop(script) end)

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_first_turn},
          id: "route_first_turn",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route First Turn"
        ],
        config: [models: [original_model]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})

    {:ok, selection} =
      MingaAgent.ModelResolver.resolve(
        "route_first_turn:#{model_id}",
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{}, nil),
        inference_routes: registry
      )

    session =
      start_supervised!(
        {MingaAgent.Session,
         provider: MingaAgent.Providers.Native,
         persist?: false,
         hooks_enabled?: false,
         initial_model_selection: selection,
         model_name: MingaAgent.ModelSelection.id(selection),
         provider_opts: [
           credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
           model_resolver_opts: [
             inference_routes: registry,
             models: [],
             providers: []
           ]
         ]},
        id: :first_turn_contributed_validation_session
      )

    # Confirm the brand-new session starts with its initial system message in Transcript.
    assert [{:system, _, _}] = MingaAgent.Session.messages(session)

    # Switching account before the first user turn is rejected cleanly.
    :ok =
      MingaAgent.InferenceRouteRegistry.report_status(
        registry,
        reporter,
        {:ready, "other-acct"}
      )

    assert {:error, account_message} = Session.send_prompt(session, "First prompt")
    assert account_message =~ "account changed"
    assert [{:system, _, _}] = Session.messages(session)
    assert Session.get_queued_messages(session) == {[], []}
    refute_received {:fixture_route_request, ^model_id, _}

    # Mutate the route's declaration after Session startup, before the first user turn.
    {:ok, reporter_2} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_first_turn},
          id: "route_first_turn",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route First Turn"
        ],
        config: [models: [changed_model]]
      )

    :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_2, {:ready, "acct"})

    assert {:error, message} = Session.send_prompt(session, "First prompt")
    assert message =~ "declaration changed"
    assert [{:system, _, _}] = Session.messages(session)
    assert Session.get_queued_messages(session) == {[], []}
    refute_received {:fixture_route_request, ^model_id, _}
  end

  test "late validate_configured_provider returns typed :provider_unavailable instead of raising" do
    ext_id = "ext-late-missing-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    assert {:error, {:provider_unavailable, ^ext_id, :not_found}} =
             MingaAgent.Supervisor.start_session(
               provider: ProviderOnlyRejectsModel,
               provider_id: ext_id,
               provider_source: ext_source,
               persist?: false,
               hooks_enabled?: false,
               provider_opts: [owner: self()]
             )

    assert {:ok, reporter} =
             MingaAgent.ProviderRegistry.register_with_reporter(
               id: ext_id,
               source: ext_source,
               module: ProviderOnlyRejectsModel,
               display_name: "Late Disabled"
             )

    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})
    :ok = MingaAgent.ProviderRegistry.disable(ext_id)
    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    assert {:error, {:provider_unavailable, ^ext_id, :disabled}} =
             MingaAgent.Supervisor.start_session(
               provider: ProviderOnlyRejectsModel,
               provider_id: ext_id,
               provider_source: ext_source,
               persist?: false,
               hooks_enabled?: false,
               provider_opts: [owner: self()]
             )
  end

  test "stream-boundary contributed validation rejects a route replaced during prompt preparation and recovers the Home draft",
       ctx do
    events = :"route_stream_events_#{System.unique_integer([:positive])}"
    registry = :"route_stream_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    original_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "stream-model",
        display_name: "Stream Boundary Model",
        context_window: 128_000,
        reasoning_levels: ["off"]
      )

    changed_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "stream-model",
        display_name: "Stream Boundary Model",
        context_window: 16_000,
        reasoning_levels: ["off"]
      )

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_stream},
          id: "route_stream",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Stream"
        ],
        config: [models: [original_model]]
      )

    :ok =
      MingaAgent.InferenceRouteRegistry.report_status(
        registry,
        reporter,
        {:ready, "fixture@example.com"}
      )

    editor =
      open_home(ctx,
        events_registry: events,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: registry,
            models: [],
            providers: []
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Stream Boundary Model"
      end)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
    )

    assert Launchpad.send_ready?(editor_state(editor))

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Stream boundary draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", from, {:start_session, session_opts}}

    session =
      start_supervised!(
        {MingaAgent.Session,
         session_opts
         |> Keyword.delete(:start_token)
         |> Keyword.merge(persist?: false, hooks_enabled?: false)},
        id: :stream_boundary_session
      )

    provider = MingaAgent.Session.get_provider(session)
    assert is_pid(provider)
    :ok = :sys.suspend(provider)
    :erlang.trace(session, true, [:send])

    try do
      GenServer.reply(from, {:ok, Keyword.fetch!(session_opts, :session_id), session})

      # Confirm Session passed initial validation and reached prefix preparation on Native before mutating the route.
      assert_receive {:trace, ^session, :send, {:"$gen_call", _, {:preview_prefix, _, _}},
                      ^provider}

      {:ok, reporter_2} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_stream},
            id: "route_stream",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route Stream"
          ],
          config: [models: [changed_model]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(
          registry,
          reporter_2,
          {:ready, "fixture@example.com"}
        )
    after
      :erlang.trace(session, false, [:send])
      :ok = :sys.resume(provider)
    end

    wait_until(editor, fn st ->
      agent_error = st.shell_runtime.state.agent_surfaces.presentation.error

      MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
        "Stream boundary draft" and
        is_binary(agent_error) and
        agent_error =~ "declaration changed"
    end)

    refute_receive {:fixture_route_request, _, _}, 100
  end

  test "stream-boundary contributed validation rejects a same-declaration :unknown route replacement during prompt preparation",
       ctx do
    defmodule UnknownReplacementRoute do
      @behaviour MingaAgent.InferenceRoute

      @impl true
      def models(config), do: Keyword.get(config, :models, [])

      @impl true
      def availability(_route_id, _cred) do
        receive do
          :never -> {:ready, "never"}
        end
      end

      @impl true
      def stream(_req), do: {:error, :unexpected_stream}

      @impl true
      def classify_error(_err), do: {:provider_error, "unused"}
    end

    events = :"route_stream_unknown_events_#{System.unique_integer([:positive])}"
    registry = :"route_stream_unknown_registry_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

    original_model =
      MingaAgent.Test.FixtureInferenceRoute.model(
        id: "stream-unknown-model",
        display_name: "Stream Unknown Model",
        context_window: 128_000,
        reasoning_levels: ["off"]
      )

    {:ok, reporter} =
      MingaAgent.InferenceRouteRegistry.register(
        registry,
        [
          source: {:extension, :route_stream_unknown},
          id: "route_stream_unknown",
          module: MingaAgent.Test.FixtureInferenceRoute,
          display_name: "Route Stream Unknown"
        ],
        config: [models: [original_model]]
      )

    :ok =
      MingaAgent.InferenceRouteRegistry.report_status(
        registry,
        reporter,
        {:ready, "fixture@example.com"}
      )

    editor =
      open_home(ctx,
        events_registry: events,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [
            inference_routes: registry,
            models: [],
            providers: []
          ]
        ]
      )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
    await_picker_fetch(editor)
    {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

    {idx, _id, _item} =
      Enum.find(pui.activation_offer.items, fn {_idx, _id, item} ->
        item.label == "Stream Unknown Model"
      end)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
    )

    assert Launchpad.send_ready?(editor_state(editor))

    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Unknown replacement draft"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", from, {:start_session, session_opts}}

    session =
      start_supervised!(
        {MingaAgent.Session,
         session_opts
         |> Keyword.delete(:start_token)
         |> Keyword.merge(persist?: false, hooks_enabled?: false)},
        id: :stream_boundary_unknown_session
      )

    provider = MingaAgent.Session.get_provider(session)
    assert is_pid(provider)
    :ok = :sys.suspend(provider)
    :erlang.trace(session, true, [:send])

    try do
      GenServer.reply(from, {:ok, Keyword.fetch!(session_opts, :session_id), session})

      assert_receive {:trace, ^session, :send, {:"$gen_call", _, {:preview_prefix, _, _}},
                      ^provider}

      # Re-register the same declaration with availability staying :unknown.
      {:ok, _reporter_2} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_stream_unknown},
            id: "route_stream_unknown",
            module: UnknownReplacementRoute,
            display_name: "Route Stream Unknown"
          ],
          config: [models: [original_model]]
        )
    after
      :erlang.trace(session, false, [:send])
      :ok = :sys.resume(provider)
    end

    wait_until(editor, fn st ->
      agent_error = st.shell_runtime.state.agent_surfaces.presentation.error

      MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
        "Unknown replacement draft" and
        is_binary(agent_error) and
        agent_error =~ "has not confirmed its account yet"
    end)

    refute_receive {:fixture_route_request, _, _}, 100
  end

  test "cold Home with agent_catalog_preload: false and stored Native credentials triggers discovery on demand from selector and Send",
       ctx do
    assert Application.get_env(:minga, :agent_catalog_preload, true) == false
    {credentials_path, cleanup} = setup_clean_shared_discovery()
    prev_provider = Options.get(:agent_provider)

    on_exit(fn ->
      {:ok, _} = Options.set(:agent_provider, prev_provider)
      cleanup.()
    end)

    {:ok, _} = Options.set(:agent_provider, :auto)
    {:ok, _} = Options.set(:agent_model, nil)
    drain_shared_discovery_events()

    assert {:ok, :ready} = MingaAgent.ModelCatalog.load()
    File.mkdir_p!(Path.dirname(credentials_path))
    File.write!(credentials_path, JSON.encode!(%{"openai" => "fixture-openai-key"}))
    assert Process.whereis(MingaAgent.ModelDiscovery) == nil

    picker_editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: []
      )

    send(
      picker_editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
    )

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
             editor_state(picker_editor).shell_runtime.state.modal

    await_picker_fetch(picker_editor)
    {:picker, %{picker_ui: pui}} = editor_state(picker_editor).shell_runtime.state.modal

    assert Enum.any?(pui.activation_offer.items, fn {_i, _id, item} ->
             item.label != "Connect another provider…"
           end)

    # Reset ModelDiscovery so Send also tests cold on-demand discovery with agent_catalog_preload: false.
    if pid = Process.whereis(MingaAgent.ModelDiscovery) do
      _ = DynamicSupervisor.terminate_child(MingaAgent.ModelDiscovery.Supervisor, pid)
    end

    assert Process.whereis(MingaAgent.ModelDiscovery) == nil

    send_editor =
      open_home(ctx,
        events_registry: Minga.Events.default_registry(),
        agent_provider_module: MingaAgent.Providers.Native,
        agent_session_manager: self(),
        agent_provider_opts: []
      )

    send(
      send_editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Cold preload false send"}}}
    )

    send(
      send_editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    pending = editor_state(send_editor)
    assert pending.workspace.launchpad.pending_submit? == true
    assert pending.workspace.launchpad.composer_text == "Cold preload false send"
    assert pending.shell_runtime.state.notice.message == "Checking available models…"

    assert_receive {:"$gen_call", from, {:start_session, start_opts}}

    assert %MingaAgent.ModelSelection{
             credential: %MingaAgent.ModelSelection.Credential.ApiKey{provider: "openai"}
           } =
             Keyword.fetch!(start_opts, :initial_model_selection)

    GenServer.reply(from, {:error, :shutdown})

    wait_until(send_editor, fn st ->
      MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
        "Cold preload false send"
    end)
  end

  test "extension becoming ready or unknown between readiness check and unavailable formatting never raises CaseClauseError",
       ctx do
    ext_id = "ext-race-format-#{System.unique_integer([:positive])}"
    ext_source = {:extension, String.to_atom(ext_id)}

    assert {:ok, reporter} =
             MingaAgent.ProviderRegistry.register_with_reporter(
               id: ext_id,
               source: ext_source,
               module: ProviderOnlyRejectsModel,
               display_name: "Race Format Ext"
             )

    on_exit(fn -> MingaAgent.ProviderRegistry.unregister_source(ext_source) end)

    :ok =
      MingaAgent.ProviderRegistry.report_status(
        reporter,
        {:unavailable, :not_signed_in, "Sign in first."}
      )

    editor =
      open_home(ctx,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
          model_resolver_opts: [models: [], providers: []]
        ]
      )

    :sys.replace_state(editor.editor, fn st ->
      home =
        Launchpad.select_model(st.workspace.launchpad, {:provider, ext_id, "Race Format Ext"})

      %{st | workspace: MingaEditor.Session.State.set_launchpad(st.workspace, home)}
      |> Launchpad.refresh_readiness()
    end)

    cached_st = editor_state(editor)
    refute Launchpad.send_ready?(cached_st)

    # Flip the registry to :ready before formatting the unavailable reason without refreshing readiness.
    :ok = MingaAgent.ProviderRegistry.report_status(reporter, {:ready, "signed in"})

    assert Launchpad.unavailable_reason(cached_st) ==
             "Race Format Ext cannot send: Sign in first."

    # Also format uncached :ready and :unknown entries directly without raising CaseClauseError.
    uncached =
      put_in(cached_st.workspace.launchpad.readiness_cache, nil)

    assert Launchpad.unavailable_reason(uncached) == "Race Format Ext is unavailable."

    assert {:ok, _reporter_2} =
             MingaAgent.ProviderRegistry.register_with_reporter(
               id: ext_id,
               source: ext_source,
               module: ProviderOnlyRejectsModel,
               display_name: "Race Format Ext"
             )

    assert Launchpad.unavailable_reason(uncached) == "Race Format Ext is unavailable."
  end

  defp drain_shared_discovery_events do
    receive do
      {:minga_event, :agent_shared_model_discovery_changed, %{}} ->
        drain_shared_discovery_events()
    after
      0 -> :ok
    end
  end

  defp collect_credential_calls(owner, calls) do
    receive do
      {:trace, _pid, :call, call} ->
        collect_credential_calls(owner, [call | calls])

      {:take, caller} ->
        send(caller, {:credential_calls, calls})
        collect_credential_calls(owner, [])

      :stop ->
        :ok
    end
  end

  defp hold_home_start(editor, draft) do
    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, draft}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert_receive {:"$gen_call", from, {:start_session, opts}}
    {from, opts}
  end

  # Release only this editor's request through a real manager and Session.
  defp release_home_start({from, opts}) do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    manager = start_supervised!({SessionManager, name: nil, session_supervisor: supervisor})
    opts = Keyword.put(opts, :session_store_dir, TempDir.create!())

    request = SessionManager.request_start_session(manager, opts)

    assert {:reply, {:ok, _id, _session} = reply} =
             :gen_server.wait_response(request, Call.timeout())

    GenServer.reply(from, reply)
  end

  defp assert_home_start_refused(editor, draft, reason) do
    wait_until(
      editor,
      fn st ->
        ui = st.workspace.agent_ui
        error = TraditionalState.agent(st.shell_runtime.state).error

        match?(%StartFailure{remedy: {:retry, :provider}}, UIState.start_failure(ui)) and
          PromptBuffer.prompt_text(ui) == draft and
          is_binary(error) and error =~ reason
      end,
      message: "the Agent did not show the provider startup failure and restore the Home draft"
    )
  end

  defp assert_single_home_turn(state, draft, reply) do
    session = Conversations.session(state)
    assert is_pid(session)

    assert HandledObserver.await(session, fn _ ->
             Session.status(session) == :idle and {:assistant, reply} in Session.messages(session)
           end)

    assert [^draft] = for({:user, text} <- Session.messages(session), do: text)
    assert Session.get_queued_messages(session) == {[], []}
    refute EffectScheduler.active?(state.effect_scheduler, TurnRequest)
  end

  defp home_empty_state(state) do
    state
    |> MingaEditor.Frontend.Emit.Context.from_editor_state()
    |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()
  end

  defp native_test_model(model_id, display_name, reasoning_options) do
    %{
      id: "openai/#{model_id}",
      provider: :openai,
      name: display_name,
      provider_model_id: model_id,
      aliases: [],
      deprecated: false,
      retired: false,
      catalog_only: false,
      modalities: %{"input" => ["text"], "output" => ["text"]},
      capabilities: %{
        "tools" => %{"enabled" => true},
        "streaming" => %{"text" => true}
      },
      limits: %{"context" => 200_000, "input" => nil, "output" => 8_192},
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          transport: "http",
          provider_model_id: model_id,
          base_url: "https://api.openai.example/v1",
          path: "/chat/completions"
        }
      },
      extra: %{"reasoning_options" => reasoning_options},
      cost: %{}
    }
  end

  defp stream_text_reply(text) do
    {:ok, metadata_handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 1, output_tokens: 1}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [
         ReqLLM.StreamChunk.text(text),
         ReqLLM.StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ],
       metadata_handle: metadata_handle,
       cancel: fn -> :ok end,
       model: %LLMDB.Model{provider: :openai, id: "gpt-second", model: "gpt-second"},
       context: ReqLLM.Context.new([])
     }}
  end
end
