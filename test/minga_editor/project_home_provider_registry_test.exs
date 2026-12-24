defmodule MingaEditor.ProjectHomeProviderRegistryTest do
  # Mutates the application-wide ProviderRegistry, so these tests run synchronously.
  # Keeping them separate prevents extension registrations from leaking into async tests.
  use Minga.Test.EditorCase, async: false

  alias Minga.Test.Call
  alias MingaEditor.State.Launchpad

  setup do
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

    send(editor.editor, {:minga_input, {:gui_action, :empty_state_pick_model}})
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
      {:minga_input, {:gui_action, {:empty_state_composer_change, "Use Native"}}}
    )

    send(editor.editor, {:minga_input, {:gui_action, :empty_state_composer_submit}})

    assert_receive {:native_llm_called, "gpt-native"}

    # A non-ms2 Native catalog spec whose provider prefix collides with an extension ID is not misrouted.
    {:ok, _} = Minga.Config.Options.set(options, :agent_provider, :auto)
    {:ok, _} = Minga.Config.Options.set(options, :agent_model, "#{ext_id}:model-one")

    colliding =
      open_home(ctx,
        options_server: options,
        agent_provider_module: nil,
        agent_session_manager: self(),
        agent_provider_opts: [
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts: resolver_opts
        ]
      )

    assert home_empty_state(editor_state(colliding)).provider_status == :connected

    send(
      colliding.editor,
      {:minga_input, {:gui_action, {:empty_state_composer_change, "Catalog"}}}
    )

    send(colliding.editor, {:minga_input, {:gui_action, :empty_state_composer_submit}})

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
      {:minga_input, {:gui_action, {:empty_state_composer_change, "Keep draft"}}}
    )

    send(editor.editor, {:minga_input, {:gui_action, :empty_state_composer_submit}})

    state = editor_state(editor)
    assert state.workspace.launchpad.composer_text == "Keep draft"
    assert state.shell_runtime.state.notice.message =~ "Start the extension daemon."

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
             state.shell_runtime.state.modal

    send_keys_sync(editor, "<Esc>")
    assert editor_state(editor).shell_runtime.state.modal == :none

    send(editor.editor, {:minga_input, {:gui_action, :empty_state_pick_model}})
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
