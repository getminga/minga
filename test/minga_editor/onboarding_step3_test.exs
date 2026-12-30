defmodule MingaEditor.OnboardingStep3Test do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1]

  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.Onboarding.FinishRunner
  alias MingaEditor.Onboarding.OAuthOwner
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Appearance, ExtensionSurfaces, Frontend, Onboarding, Windows}
  alias MingaEditor.UI.Theme
  alias MingaEditor.{Window, WindowTree}

  defp step3_state(port_manager \\ self()) do
    window = Window.new_empty_state(1, 24, 80)
    workspace = %SessionState{windows: Windows.new(WindowTree.new(1), 1, 2, %{1 => window})}

    %EditorState{
      workspace: workspace,
      frontend: Frontend.new(rendering: :disabled, port_manager: port_manager),
      extension_surfaces: ExtensionSurfaces.new(sidebar_registry: __MODULE__.SidebarFixture),
      appearance: Appearance.select_theme(%Appearance{}, Theme.get!(:catppuccin_frappe))
    }
  end

  defp assert_failed_finish_worker(state) do
    onboarding = current_onboarding(state)
    assert Onboarding.finish_running?(onboarding)
    ref = onboarding.finish_ref
    assert_receive {:onboarding_finish_result, ^ref, {:error, result, _reason}, nil}
    assert result.phase == :failed
    assert result.recovery_text =~ "path is a directory"
  end

  describe "native shared clicks on the wire" do
    test "appearance adjustment is relative and scoped; View Reset still restores the wizard snapshot" do
      state = open_step3(step3_state())
      plus = onboarding_click("adjust_font_size", 1)
      minus = onboarding_click("adjust_font_size", 0)

      assert GuiActionHandler.dispatch(state, plus) == state

      appearance = OnboardingCommands.select_step(state, "appearance")
      draft_size = current_onboarding(appearance).font_size

      incremented = GuiActionHandler.dispatch(appearance, plus)
      assert current_onboarding(incremented).font_size == draft_size + 1

      decremented = GuiActionHandler.dispatch(incremented, minus)
      assert current_onboarding(decremented).font_size == draft_size

      # The View menu's legacy Reset also works away from the Appearance step.
      {:ok, {:gui_action, reset}} = Protocol.decode_event(<<0x07, 0x4E, 2>>)
      ai = OnboardingCommands.select_step(incremented, "ai")
      assert GuiActionHandler.dispatch(ai, plus) == ai
      reset_state = GuiActionHandler.dispatch(ai, reset)
      assert current_onboarding(reset_state).font_size == draft_size
      assert reset_state.appearance.font_size_override == draft_size
    end

    test "AI actions resolve the current catalog and platform and never alias credential writes" do
      options = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(options, :agent_model, "anthropic:claude-sonnet-4")
      initial = step3_state()
      initial = %{initial | interaction: %{initial.interaction | options_server: options}}
      keys = open_step3(initial, platform: :macos)
      select = onboarding_payload("set_ai_plugin_selected", 1, "claude_bridge")
      deselect = onboarding_payload("set_ai_plugin_selected", 0, "claude_bridge")
      assert GuiActionHandler.dispatch(keys, select) == keys

      ai = OnboardingCommands.select_step(keys, "ai")
      selected = GuiActionHandler.dispatch(ai, select)
      assert :claude_bridge in current_onboarding(selected).selected_plugins
      assert GuiActionHandler.dispatch(selected, select) == selected

      deselected = GuiActionHandler.dispatch(selected, deselect)
      refute :claude_bridge in current_onboarding(deselected).selected_plugins

      apple_select = onboarding_click("set_apple_intelligence", 1)
      linux = step3_state() |> open_step3(platform: :gtk4) |> OnboardingCommands.select_step("ai")
      assert GuiActionHandler.dispatch(linux, apple_select) == linux

      probe = make_ref()
      probing = %{current_onboarding(deselected) | apple_probe_ref: probe}

      available =
        deselected
        |> put_onboarding(probing)
        |> OnboardingCommands.handle_apple_probe(probe, {:ok, 4096})

      apple = GuiActionHandler.dispatch(available, apple_select)
      assert Onboarding.draft_options(current_onboarding(apple)).agent_model == "apple:system"
      restored = GuiActionHandler.dispatch(apple, onboarding_click("set_apple_intelligence", 0))

      assert Onboarding.draft_options(current_onboarding(restored)).agent_model ==
               "anthropic:claude-sonnet-4"

      expanded = GuiActionHandler.dispatch(restored, onboarding_click("set_gateway_expanded", 1))
      assert current_onboarding(expanded).gateway_expanded?
      ref = make_ref()

      verifying =
        put_onboarding(expanded, %{
          current_onboarding(expanded)
          | gateway_verify_ref: ref,
            gateway_verify_status: :verifying
        })

      collapsed =
        GuiActionHandler.dispatch(verifying, onboarding_click("set_gateway_expanded", 0))

      refute current_onboarding(collapsed).gateway_expanded?
      assert current_onboarding(collapsed).gateway_verify_ref == nil
      assert current_onboarding(collapsed).gateway_verify_status == :idle

      for action <- ["onboarding_api_key_save", "onboarding_gateway_update", "set_token"] do
        assert GuiActionHandler.dispatch(
                 collapsed,
                 onboarding_payload(action, 0, "demo-value")
               ) == collapsed
      end
    end

    test "the AI plugin click cannot add or remove an extension offered only on Extras" do
      ai = step3_state() |> open_step3() |> OnboardingCommands.select_step("ai")
      extra_id = "git_extended"
      extra_select = onboarding_payload("set_ai_plugin_selected", 1, extra_id)
      extra_deselect = onboarding_payload("set_ai_plugin_selected", 0, extra_id)

      refute :minga_git_extended in current_onboarding(ai).selected_plugins
      assert GuiActionHandler.dispatch(ai, extra_select) == ai

      extras = OnboardingCommands.select_step(ai, "extras")
      extra_toggle = onboarding_payload("toggle_extension", 0, extra_id)
      with_extra = GuiActionHandler.dispatch(extras, extra_toggle)
      assert :minga_git_extended in current_onboarding(with_extra).selected_plugins

      ai_with_extra = OnboardingCommands.select_step(with_extra, "ai")
      assert GuiActionHandler.dispatch(ai_with_extra, extra_deselect) == ai_with_extra
    end

    test "a Finish result can authorize one asynchronous retry or a Home transition from Appearance" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      File.mkdir!(config_path)

      state =
        step3_state()
        |> open_step3(config_path: config_path)
        |> OnboardingCommands.select_step("appearance")
        |> OnboardingCommands.set_font_size(16)

      open_home = onboarding_click("open_home", 0)
      retry = onboarding_click("retry_failed", 0)
      assert GuiActionHandler.dispatch(state, retry) == state
      assert GuiActionHandler.dispatch(state, open_home) == state

      failed = OnboardingCommands.finish(state, async?: false)
      assert current_onboarding(failed).active_step == :appearance
      assert current_onboarding(failed).finish.can_retry?
      assert GuiActionHandler.dispatch(failed, open_home) == failed

      retrying = GuiActionHandler.dispatch(failed, retry)
      assert GuiActionHandler.dispatch(retrying, retry) == retrying
      assert_failed_finish_worker(retrying)

      for result <- [
            %FinishResult{phase: :completed, apply_outcome: :applied, can_open_home?: true},
            %FinishResult{phase: :failed, can_continue_to_home?: true}
          ] do
        eligible =
          put_onboarding(failed, Onboarding.set_finish_result(current_onboarding(failed), result))

        assert eligible
               |> GuiActionHandler.dispatch(open_home)
               |> MingaEditor.Input.EmptyState.showing_home?()
      end
    end
  end

  defp onboarding_click(id, row) do
    {:ok, {:gui_action, action}} =
      Protocol.decode_event(<<0x07, 0x89, 194, 1::64, byte_size(id), id::binary, row::64>>)

    action
  end

  defp onboarding_payload(id, row, payload) do
    {:ok, {:gui_action, action}} =
      Protocol.decode_event(
        <<0x07, 0x8A, 194, 1::64, byte_size(id), id::binary, row::64, 0::64,
          byte_size(payload)::16, payload::binary>>
      )

    action
  end

  describe "per-platform step gating (AC 1)" do
    test "enables all five steps on both :macos and :gtk4" do
      assert Onboarding.enabled_steps(:macos) == [:keys, :appearance, :ai, :integrations, :extras]
      assert Onboarding.enabled_steps(:gtk4) == [:keys, :appearance, :ai, :integrations, :extras]

      initial = step3_state()
      st = open_step3(initial)
      onb = current_onboarding(st)
      assert onb.steps == [:keys, :appearance, :ai]
    end
  end

  describe "Apple Intelligence default-model choice (AC 4)" do
    test "drafts apple:system when eligible, restores prior hosted default on toggle off, and omits row on Linux" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :agent_model, "anthropic:claude-sonnet-4")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      onb = current_onboarding(st)
      assert_receive {:onboarding_apple_probe, ref, {:ok, 4096}}
      assert ref == onb.apple_probe_ref

      st = OnboardingCommands.handle_apple_probe(st, ref, {:ok, 4096})
      assert current_onboarding(st).apple_status == :available
      assert Onboarding.apple_can_toggle?(current_onboarding(st))

      # Toggle on drafts apple:system.
      st = OnboardingCommands.set_apple_intelligence(st, true)
      assert Onboarding.draft_options(current_onboarding(st)).agent_model == "apple:system"

      # Toggle off in the same attempt restores the pre-wizard hosted default.
      st = OnboardingCommands.set_apple_intelligence(st, false)

      assert Onboarding.draft_options(current_onboarding(st)).agent_model ==
               "anthropic:claude-sonnet-4"

      # Toggle back on and finish; apple:system is saved as default for new conversations.
      st =
        st
        |> OnboardingCommands.set_apple_intelligence(true)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert Options.get(opts, :agent_model) == "apple:system"
      assert File.read!(config_path) =~ ~s|Elixir.Minga.Config.set(:agent_model, "apple:system")|

      # Reopen and clear the wizard-owned choice; removes only :agent_model and resets in-memory option.
      reopened =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      assert current_onboarding(reopened).apple_selected?
      assert_receive {:onboarding_apple_probe, ref2, {:ok, 4096}}

      cleared =
        reopened
        |> OnboardingCommands.handle_apple_probe(ref2, {:ok, 4096})
        |> OnboardingCommands.set_apple_intelligence(false)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      refute File.read!(config_path) =~ ":agent_model"
      assert Options.get(opts, :agent_model) == nil
      assert current_onboarding(cleared).finish.phase == :completed

      # Linux omits the row completely.
      linux_st =
        open_step3(st,
          platform: :gtk4,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      model = OnboardingBuilder.build_model(current_onboarding(linux_st), nil, :gtk4)
      refute model.ai.apple_intelligence.visible?
    end

    test "shows external config source when another file selects apple:system and preserves untouched defaults on cancel" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :agent_model, "openai:gpt-5")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        Path.join(dir, "after.exs"),
        ~s|use Minga.Config\nset :agent_model, "apple:system"\n|
      )

      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      onb = current_onboarding(st)
      assert onb.apple_selected?
      assert onb.apple_source_label == "Set in after.exs"
      refute Onboarding.apple_can_toggle?(onb)

      # Cancel preserves prior option.
      _cancelled = OnboardingCommands.cancel(st)
      assert Options.get(opts, :agent_model) == "openai:gpt-5"
    end

    test "flags and disables Apple Intelligence toggle when external file sets a non-Apple agent_model" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        Path.join(dir, "after.exs"),
        ~s|use Minga.Config\nset :agent_model, "anthropic:claude-sonnet-4"\n|
      )

      st =
        open_step3(initial,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      onb = current_onboarding(st)
      refute onb.apple_selected?
      assert onb.apple_source_label == "Set in after.exs"
      refute Onboarding.apple_can_toggle?(onb)
    end

    test "unsupported Mac shows :unavailable with reason" do
      initial = step3_state()
      st = open_step3(initial, platform: :macos)

      st =
        OnboardingCommands.start_apple_probe(st,
          apple_probe_fun: fn -> {:error, :unsupported} end
        )

      assert_receive {:onboarding_apple_probe, ref, {:error, :unsupported}}
      st = OnboardingCommands.handle_apple_probe(st, ref, {:error, :unsupported})
      assert current_onboarding(st).apple_status == :unavailable
      assert current_onboarding(st).apple_reason != ""
      refute Onboarding.apple_can_toggle?(current_onboarding(st))
    end
  end

  describe "Direct API keys and serialized OAuth owner (AC 5)" do
    test "API keys commit immediately to credentials.json, appear BEAM-masked, survive cancel, and delete cleanly" do
      dir = tmp_dir()
      cred_opts = [config_dir: dir]
      initial = step3_state()
      st = open_step3(initial, credential_opts: cred_opts)

      st =
        OnboardingCommands.api_key_save(st, "anthropic", "sk-ant-1234567890xyz",
          credential_opts: cred_opts
        )

      st = OnboardingCommands.api_key_save(st, "openai", "short", credential_opts: cred_opts)

      [anth, openai] = current_onboarding(st).saved_api_keys
      assert anth.provider_id == "anthropic"
      assert anth.masked_value == "sk-a••••xyz"
      assert openai.masked_value == "••••••"

      # Survives wizard cancel.
      _cancelled = OnboardingCommands.cancel(st)
      assert {:ok, "sk-ant-1234567890xyz", :file} = Credentials.resolve("anthropic", cred_opts)

      # Delete removes immediately.
      reopened = open_step3(initial, credential_opts: cred_opts)

      reopened =
        OnboardingCommands.api_key_delete(reopened, "anthropic", credential_opts: cred_opts)

      assert :error = Credentials.resolve("anthropic", cred_opts)
      assert [_only_openai] = current_onboarding(reopened).saved_api_keys
    end

    test "serialized OAuthOwner prevents commit after cancel and leaves oauth.json untouched" do
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")
      test_pid = self()

      owner =
        start_supervised!(
          {OAuthOwner,
           oauth_path: oauth_path,
           write_fun: fn _secret, _path ->
             send(test_pid, :write_invoked)
             :ok
           end}
        )

      {:ok, ref} = OAuthOwner.begin(owner)
      assert :ok = OAuthOwner.cancel(owner, ref)

      assert {:error, :cancelled} =
               OAuthOwner.commit_oauth(owner, ref, Secret.new(%{access: "tok"}))

      refute_received :write_invoked
      refute File.exists?(oauth_path)
    end

    test "browser launch failure retires pending manual flow and retry starts a fresh operation" do
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")
      owner = start_supervised!({OAuthOwner, oauth_path: oauth_path})
      test_pid = self()
      initial = step3_state()
      st = open_step3(initial, oauth_path: oauth_path, oauth_owner: owner)

      st =
        OnboardingCommands.oauth_start(st,
          oauth_flow_fun: fn _opts ->
            {:manual_required, "https://auth.openai.com/x", "flow-ref-1"}
          end,
          expire_manual_fun: fn flow_ref ->
            send(test_pid, {:expired, flow_ref})
            :ok
          end
        )

      first_ref = current_onboarding(st).oauth_ref
      assert_receive {:expired, "flow-ref-1"}
      assert_receive {:onboarding_oauth_result, ^first_ref, {:error, :browser_launch_failed}}

      st = OnboardingCommands.handle_oauth_result(st, first_ref, {:error, :browser_launch_failed})
      model = OnboardingBuilder.build_model(current_onboarding(st), nil, :macos)
      assert model.ai.oauth.status == :failed
      assert model.ai.oauth.action_label == "Retry sign-in"
      assert model.ai.config_preview_footnote =~ "credentials.json"
      assert model.ai.config_preview_footnote =~ "oauth.json"
      assert model.ai.config_preview_footnote =~ "Cancel"

      # Retry starts a fresh operation with a new ref and commits via real write_fun + {:ok, :openai}.
      st2 =
        OnboardingCommands.oauth_start(st,
          oauth_flow_fun: fn flow_opts ->
            write_fun = Keyword.fetch!(flow_opts, :write_fun)

            :ok =
              write_fun.(%{
                access: "new-tok",
                refresh: nil,
                expires: nil,
                account_id: "acct"
              })

            {:ok, :openai}
          end
        )

      second_ref = current_onboarding(st2).oauth_ref
      assert second_ref != first_ref
      assert_receive {:onboarding_oauth_result, ^second_ref, :ok}
      st2 = OnboardingCommands.handle_oauth_result(st2, second_ref, :ok)
      assert current_onboarding(st2).oauth_status == :signed_in
      assert File.read!(oauth_path) =~ "new-tok"
    end

    test "real OAuthFlow.run/1 commits via OAuthOwner, cancels cleanly, and stops owned OAuthOwner on close" do
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")
      test_pid = self()
      initial = step3_state()

      # Spawn without injecting oauth_owner so Commands.Onboarding owns and tears down OAuthOwner.
      st = open_step3(initial, oauth_path: oauth_path)

      fake_server = fn _bandit_opts ->
        Agent.start(fn -> :ok end)
      end

      # 1. Start real OAuthFlow.run/1 and cancel it mid-wait; verify listener/registration releases.
      st =
        OnboardingCommands.oauth_start(st,
          oauth_path: oauth_path,
          oauth_flow_fun: fn flow_opts ->
            MingaAgent.OAuth.Flow.run(
              Keyword.merge(flow_opts,
                port: 14_550,
                fallback_port: 14_551,
                start_server_fun: fake_server,
                launch_fun: fn _url ->
                  send(test_pid, :browser_launched)
                  :ok
                end
              )
            )
          end
        )

      owned_owner = current_onboarding(st).oauth_owner
      flow_pid = current_onboarding(st).oauth_worker_pid
      assert is_pid(owned_owner)
      assert is_pid(flow_pid)
      assert Process.alive?(owned_owner)
      first_ref = current_onboarding(st).oauth_ref
      assert_receive :browser_launched
      assert Process.whereis(:minga_oauth_flow) == flow_pid

      st = OnboardingCommands.oauth_cancel(st)
      assert_receive {:onboarding_oauth_result, ^first_ref, {:error, :cancelled}}
      # Give the worker a moment to finish its after block and unregister.
      ref = Process.monitor(flow_pid)
      assert_receive {:DOWN, ^ref, :process, ^flow_pid, _reason}
      assert Process.whereis(:minga_oauth_flow) == nil
      refute File.exists?(oauth_path)

      # 2. Retry immediately succeeds through real OAuthFlow.run/1 + write_fun -> {:ok, :openai}.
      st2 =
        OnboardingCommands.oauth_start(st,
          oauth_path: oauth_path,
          oauth_flow_fun: fn flow_opts ->
            worker_pid = self()

            MingaAgent.OAuth.Flow.run(
              Keyword.merge(flow_opts,
                port: 14_550,
                fallback_port: 14_551,
                start_server_fun: fake_server,
                launch_fun: fn url ->
                  state_param =
                    url
                    |> URI.parse()
                    |> Map.fetch!(:query)
                    |> URI.decode_query()
                    |> Map.fetch!("state")

                  send(worker_pid, {:oauth_callback, "auth-code", state_param})
                  :ok
                end,
                exchange_fun: fn "auth-code", _verifier, _port ->
                  {:ok,
                   %{access: "real-flow-tok", refresh: nil, expires: nil, account_id: "acct-1"}}
                end
              )
            )
          end
        )

      second_ref = current_onboarding(st2).oauth_ref
      assert_receive {:onboarding_oauth_result, ^second_ref, :ok}
      st2 = OnboardingCommands.handle_oauth_result(st2, second_ref, :ok)
      assert current_onboarding(st2).oauth_status == :signed_in
      assert File.read!(oauth_path) =~ "real-flow-tok"

      # 3. Closing wizard stops the owned OAuthOwner process cleanly.
      owner_ref = Process.monitor(owned_owner)
      _closed = OnboardingCommands.cancel(st2)
      assert_receive {:DOWN, ^owner_ref, :process, ^owned_owner, :normal}
    end
  end

  describe "gateway verification, rollback, and duplicate-name rejection (AC 6, 7)" do
    test "URL edit after verify discards late /models result and collapsing preserves existing gateway" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]

      # Pre-populate an existing gateway credential.
      {:ok, existing_gw} = ModelGateway.new("corp", base_url: "https://corp.example/v1")
      :ok = Credentials.store_gateway(existing_gw, "orig-token", ["m1"], cred_opts)

      initial = step3_state()

      st =
        open_step3(initial,
          config_path: config_path,
          gui_settings_path: gui_path,
          credential_opts: cred_opts,
          route_registry: nil
        )
        |> OnboardingCommands.gateway_toggle(true)
        |> OnboardingCommands.gateway_update({:set_name, "acme"})
        |> OnboardingCommands.gateway_update({:set_base_url, "https://acme.example/v1"})
        |> OnboardingCommands.gateway_update({:set_token, "draft-tok"})
        |> OnboardingCommands.gateway_verify(
          credential_opts: cred_opts,
          route_registry: nil,
          verify_fun: fn _gw, _tok -> {:ok, ["llama-3"]} end
        )

      verify_ref = current_onboarding(st).gateway_verify_ref
      fp = Onboarding.gateway_draft_fingerprint(current_onboarding(st))
      assert_receive {:onboarding_gateway_verify_result, ^verify_ref, ^fp, {:ok, ["llama-3"]}}

      # User edits URL before late result arrives.
      st = OnboardingCommands.gateway_update(st, {:set_base_url, "https://other.example/v1"})
      st = OnboardingCommands.handle_gateway_verify_result(st, verify_ref, fp, {:ok, ["llama-3"]})

      assert current_onboarding(st).gateway_verify_status == :idle
      assert current_onboarding(st).gateway_discovered_models == []

      # Collapsing card keeps existing saved gateway credential intact.
      _st = OnboardingCommands.gateway_toggle(st, false)
      assert {:ok, cred} = Credentials.route_credential("gateway-corp", cred_opts)
      assert {:ok, "orig-token"} = ModelGateway.bound_token(existing_gw, cred)
    end

    test "rollback on save failure restores config, overlay, and only the new gateway credential" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      original_config = "use Minga.Config\n# original\n"
      File.write!(config_path, original_config)
      File.write!(gui_path, "use Minga.Config\nset :theme, :astrodark\n")

      writer = start_supervised!({Writer, name: nil, path: gui_path})
      {:ok, existing_gw} = ModelGateway.new("corp", base_url: "https://corp.example/v1")
      :ok = Credentials.store_gateway(existing_gw, "corp-token", ["m1"], cred_opts)
      {:ok, new_gw} = ModelGateway.new("acme", base_url: "https://acme.example/v1")

      # Direction 1: post-credential hook failure rolls back new gateway, overlay, and config.
      assert {:error, result, _msg} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: new_gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{
                     gateway: new_gw,
                     token: Secret.new("acme-token"),
                     discovered_ids: ["g1"]
                   }
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts,
                 after_credential_hook: fn -> {:error, :simulated_failure} end
               )

      assert result.phase == :failed
      assert result.apply_outcome == :pending
      refute result.can_open_home?
      refute result.can_continue_to_home?
      assert File.read!(config_path) == original_config
      assert File.read!(gui_path) =~ ":astrodark"
      refute MapSet.member?(Credentials.gateway_credential_names(cred_opts), "acme")
      assert MapSet.member?(Credentials.gateway_credential_names(cred_opts), "corp")

      # Direction 2: credential claim fails AFTER config.exs and overlay writes;
      # both roll back while an unrelated Writer edit accepted concurrently survives and flushes.
      assert {:error, result2, _msg2} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: new_gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{
                     gateway: new_gw,
                     token: Secret.new("acme-token"),
                     discovered_ids: ["g1"]
                   }
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts,
                 after_credential_hook: fn ->
                   # Confirm config.exs and overlay were already written/cleared before failure triggers rollback.
                   assert File.read!(config_path) =~ "acme"
                   refute File.read!(gui_path) =~ "set :theme"
                   :ok = Writer.persist(writer, :font_size, 23)
                   {:error, :simulated_failure}
                 end
               )

      assert result2.phase == :failed
      assert result2.apply_outcome == :pending
      assert File.read!(config_path) == original_config
      :ok = Writer.flush(writer)
      gui_after_race = File.read!(gui_path)
      assert gui_after_race =~ "set :theme, :astrodark"
      assert gui_after_race =~ "set :font_size, 23"
      assert MapSet.size(Credentials.gateway_credential_names(cred_opts)) == 1
    end

    test "failed credential claim on missing config.exs leaves no config.exs or reserved gateway name on disk" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      refute File.exists?(config_path)

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      {:ok, gw} = ModelGateway.new("acme", base_url: "https://acme.example/v1")

      assert {:error, result, _msg} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{
                     gateway: gw,
                     token: Secret.new("acme-token"),
                     discovered_ids: ["g1"]
                   }
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts,
                 claim_gateway_fun: fn _tok, _gw, _ids, _opts -> {:error, :eacces} end
               )

      assert result.phase == :failed
      assert result.apply_outcome == :pending
      refute File.exists?(config_path)
      assert MapSet.size(Credentials.gateway_credential_names(cred_opts)) == 0
    end

    test "gateway-only Finish activates gateway; gateway + pending extension reports saved_for_next_launch; rejected and partial reloads report honestly" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      registry = start_supervised!({InferenceRouteRegistry, name: nil})
      {:ok, gw} = ModelGateway.new("acme", base_url: "https://acme.example/v1")

      # Gateway-only Finish registers gateway before Home opens.
      assert {:ok, applied} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{editing_model: :vim}, new_gateway: gw},
                   overlay_keys: [:editing_model],
                   gateway_commit: %{
                     gateway: gw,
                     token: Secret.new("tok"),
                     discovered_ids: ["m1"]
                   }
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: registry,
                 credential_opts: cred_opts,
                 restart_reason_fun: fn _src -> nil end,
                 reload_fun: fn ->
                   :ok = ModelGateway.install(registry, [gw], cred_opts)
                   {:evaluated, :ok, nil, nil}
                 end
               )

      assert applied.phase == :completed
      assert applied.apply_outcome == :applied
      assert applied.can_open_home?
      assert {:ok, _entry} = InferenceRouteRegistry.lookup(registry, "gateway-acme")

      # Earlier extension change pending restart -> saved_for_next_launch.
      {:ok, gw2} = ModelGateway.new("beta", base_url: "https://beta.example/v1")

      assert {:ok, deferred} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{editing_model: :vim}, new_gateway: gw2},
                   overlay_keys: [:editing_model],
                   gateway_commit: %{
                     gateway: gw2,
                     token: Secret.new("tok2"),
                     discovered_ids: ["m2"]
                   },
                   changed_extensions: [:claude_bridge]
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: registry,
                 credential_opts: cred_opts,
                 restart_reason_fun: fn _src ->
                   "Extension declarations changed; restart Minga before config reload"
                 end
               )

      assert deferred.phase == :completed
      assert deferred.apply_outcome == :saved_for_next_launch
      assert deferred.can_open_home?
      assert deferred.restart_summary =~ "Claude Code"

      # Rejected reload after successful Save.
      assert {:error, rejected, _} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{editing_model: :vim}},
                   overlay_keys: [:editing_model]
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: registry,
                 credential_opts: cred_opts,
                 restart_reason_fun: fn _src -> nil end,
                 reload_fun: fn -> {:rejected, "busy extension refused stop"} end
               )

      assert rejected.phase == :failed
      assert rejected.apply_outcome == :rejected
      assert rejected.can_retry?
      refute rejected.can_open_home?
      assert rejected.can_continue_to_home?

      # Partially applied reload with eval failure warns about routes.
      assert {:error, partial, _} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{editing_model: :vim}},
                   overlay_keys: [:editing_model]
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: registry,
                 credential_opts: cred_opts,
                 restart_reason_fun: fn _src -> nil end,
                 reload_fun: fn ->
                   {:evaluated, {:error, "syntax error"}, %{message: "boom"}, nil}
                 end
               )

      assert partial.phase == :failed
      assert partial.apply_outcome == :partially_applied
      assert partial.recovery_text =~ "routes"
      assert partial.can_retry?
      assert partial.can_continue_to_home?
    end

    test "locks navigation and input while finish.phase == :running" do
      initial = step3_state()
      st = open_step3(initial)
      ref = make_ref()

      st =
        put_onboarding(
          st,
          Onboarding.set_finish_running(current_onboarding(st), ref)
        )

      assert Onboarding.finish_running?(current_onboarding(st))
      assert OnboardingCommands.next(st) == st
      assert OnboardingCommands.back(st) == st
      assert OnboardingCommands.cancel(st) == st
      assert {:handled, ^st} = OnboardingInput.handle_key(st, 27, 0)
    end

    test "retry_failed after rejected reload on gateway save skips Save and cancel publishes saved-on-disk notice" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      registry = start_supervised!({InferenceRouteRegistry, name: nil})
      initial = step3_state()

      st =
        open_step3(initial,
          config_path: config_path,
          gui_settings_path: gui_path,
          credential_opts: cred_opts,
          route_registry: registry
        )
        |> OnboardingCommands.gateway_toggle(true)
        |> OnboardingCommands.gateway_update({:set_name, "acme"})
        |> OnboardingCommands.gateway_update({:set_base_url, "https://acme.example/v1"})
        |> OnboardingCommands.gateway_update({:set_token, "tok"})
        |> OnboardingCommands.gateway_verify(
          credential_opts: cred_opts,
          route_registry: registry,
          verify_fun: fn _gw, _tok -> {:ok, ["m1"]} end
        )

      vref = current_onboarding(st).gateway_verify_ref
      fp = Onboarding.gateway_draft_fingerprint(current_onboarding(st))
      assert_receive {:onboarding_gateway_verify_result, ^vref, ^fp, {:ok, ["m1"]}}
      st = OnboardingCommands.handle_gateway_verify_result(st, vref, fp, {:ok, ["m1"]})

      # Initial Finish saves config + gateway credential, but reload is rejected.
      st =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end,
          async?: false
        )

      onb = current_onboarding(st)
      assert onb.config_saved?
      assert onb.gateway_saved?
      assert onb.finish.apply_outcome == :rejected
      assert onb.finish.can_retry?
      assert onb.finish.can_continue_to_home?

      # Retry while still rejected skips Save (no duplicate gateway error!) and keeps can_continue_to_home?.
      st_still_rejected =
        OnboardingCommands.retry_failed(st,
          writer_server: writer,
          loader_server: nil,
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "still locked"} end,
          async?: false
        )

      assert current_onboarding(st_still_rejected).finish.apply_outcome == :rejected
      assert current_onboarding(st_still_rejected).finish.can_continue_to_home?

      # Cancel after successful Save emits a clear notice mentioning config.exs and credentials.json.
      cancelled = OnboardingCommands.cancel(st_still_rejected)
      assert current_onboarding(cancelled) == nil
      notice_msg = MingaEditor.Shell.Traditional.NoticeWorkflow.message(cancelled)
      assert notice_msg =~ "remain saved"
      assert notice_msg =~ "config.exs"
      assert notice_msg =~ "credentials.json"

      # Retry once reload succeeds completes cleanly without re-saving.
      st_ok =
        OnboardingCommands.retry_failed(st_still_rejected,
          writer_server: writer,
          loader_server: nil,
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          async?: false
        )

      assert current_onboarding(st_ok).finish.phase == :completed
      assert current_onboarding(st_ok).finish.apply_outcome == :applied
      assert current_onboarding(st_ok).finish.can_open_home?
    end

    test "verified_gateway_struct/1 uses cached gateway_existing_names without hitting global registry" do
      initial = step3_state()
      st = open_step3(initial)

      onb =
        current_onboarding(st)
        |> Onboarding.set_existing_gateway_names(MapSet.new(["taken"]))
        |> Onboarding.set_gateway_name("taken")
        |> Onboarding.set_gateway_base_url("https://taken.example/v1")
        |> Onboarding.set_gateway_token("tok")

      assert Onboarding.verified_gateway_struct(%{onb | gateway_verify_status: :verified}) == nil

      fresh_onb =
        onb
        |> Onboarding.set_gateway_name("fresh")
        |> Onboarding.set_gateway_base_url("https://fresh.example/v1")

      assert %ModelGateway{name: "fresh"} =
               Onboarding.verified_gateway_struct(%{fresh_onb | gateway_verify_status: :verified})
    end
  end

  describe "gui_action decoding for 0xA3..0xB0" do
    test "decodes all Step 3 and shared Finish outbound actions" do
      assert {:ok, {:onboarding_toggle_ai_plugin, "claude_bridge", true}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_toggle_ai_plugin(),
                 <<13::8, "claude_bridge", 1::8>>
               )

      assert {:ok, {:onboarding_set_apple_intelligence, true}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_set_apple_intelligence(),
                 <<1::8>>
               )

      assert {:ok, :onboarding_oauth_start} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_oauth_start(), <<>>)

      assert {:ok, :onboarding_oauth_cancel} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_oauth_cancel(), <<>>)

      assert {:ok, :onboarding_oauth_sign_out} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_oauth_sign_out(), <<>>)

      assert {:ok, {:onboarding_api_key_save, "anthropic", "secret"}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_api_key_save(),
                 <<9::8, "anthropic", 6::16, "secret">>
               )

      assert {:ok, {:onboarding_api_key_delete, "openai"}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_api_key_delete(),
                 <<6::8, "openai">>
               )

      assert {:ok, {:onboarding_gateway_toggle, true}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_gateway_toggle(),
                 <<1::8>>
               )

      assert {:ok, {:onboarding_gateway_update, {:set_name, "acme"}}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_gateway_update(),
                 <<0::8, 4::16, "acme">>
               )

      assert {:ok, {:onboarding_gateway_update, {:set_token, "tok"}}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_gateway_update(),
                 <<2::8, 3::16, "tok">>
               )

      assert {:ok, {:onboarding_gateway_update, {:upsert_manual_model, "m1", true, 8192, 2048}}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_gateway_update(),
                 <<4::8, 2::16, "m1", 1::8, 8192::32, 2048::32>>
               )

      assert {:ok, :onboarding_gateway_verify} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_gateway_verify(), <<>>)

      assert {:ok, :onboarding_gateway_discard_draft} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_gateway_discard_draft(),
                 <<>>
               )

      assert {:ok, {:onboarding_ai_input_focus, true}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_ai_input_focus(),
                 <<1::8>>
               )

      assert {:ok, :onboarding_retry_failed} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_retry_failed(), <<>>)

      assert {:ok, :onboarding_open_home} =
               ProtocolGUI.decode_gui_action(Opcodes.gui_action_onboarding_open_home(), <<>>)
    end
  end

  describe "review regression fixes (#6193)" do
    test "open/2 starts CLI and Apple probes automatically when :ai is in steps" do
      initial = step3_state()
      dir = tmp_dir()

      st =
        OnboardingCommands.open(initial,
          origin: :setup,
          steps: [:keys, :appearance, :ai],
          platform: :macos,
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs"),
          route_registry: nil,
          credential_opts: [config_dir: dir],
          oauth_path: Path.join(dir, "oauth.json"),
          cli_finder: fn _ -> nil end,
          apple_probe_fun: fn -> {:ok, 4096} end
        )

      onb = current_onboarding(st)
      assert is_reference(onb.cli_probe_ref)
      assert is_reference(onb.apple_probe_ref)
      assert_receive {:onboarding_cli_probe, cli_ref, _statuses}
      assert cli_ref == onb.cli_probe_ref
      assert_receive {:onboarding_apple_probe, apple_ref, {:ok, 4096}}
      assert apple_ref == onb.apple_probe_ref
    end

    test "Finish runs asynchronously by default, exposes :running, and releases lock on worker :DOWN" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st =
        open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_theme(:astrodark)

      st_running =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn ->
            send(test_pid, {:reload_started, self()})

            receive do
              :release -> {:evaluated, :ok, nil, nil}
            end
          end
        )

      onb = current_onboarding(st_running)
      assert Onboarding.finish_running?(onb)
      assert is_reference(onb.finish_ref)
      assert is_reference(onb.finish_monitor_ref)
      assert_receive {:reload_started, worker_pid}

      # Simulate abnormal worker crash and verify handle_finish_down/3 releases the lock.
      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, mon_ref, :process, ^worker_pid, :killed}
      assert mon_ref == onb.finish_monitor_ref

      assert {:handled, st_failed} =
               OnboardingCommands.handle_finish_down(st_running, mon_ref, :killed)

      failed_onb = current_onboarding(st_failed)
      refute Onboarding.finish_running?(failed_onb)
      assert failed_onb.finish.phase == :failed
      assert failed_onb.finish.can_retry?
      assert failed_onb.finish_ref == nil
      assert failed_onb.finish_monitor_ref == nil
    end

    test "GuiActionHandler finish/retry and Input.Onboarding Enter run asynchronously" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        OnboardingCommands.open(initial,
          origin: :setup,
          steps: [:keys, :appearance, :ai],
          config_path: config_path,
          gui_settings_path: gui_path,
          probe_async?: false
        )
        |> OnboardingCommands.select_step(:ai)
        |> OnboardingCommands.set_theme(:astrodark)

      # These actions must schedule the same worker. Stop it at the private source read, before it can
      # reload the application-wide config. Separate tests exercise successful Save and Apply with a private loader.
      File.mkdir!(config_path)

      assert {:handled, st_key} = OnboardingInput.handle_key(st, 13, 0)
      assert_failed_finish_worker(st_key)

      st_action =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          st,
          {:surface_action, 194, 1, "finish", 0}
        )

      assert_failed_finish_worker(st_action)

      failed_onb =
        current_onboarding(st)
        |> Onboarding.set_finish_result(%Minga.RenderModel.UI.Onboarding.FinishResult{
          phase: :failed,
          apply_outcome: :pending,
          can_retry?: true
        })

      st_retry =
        GuiActionHandler.dispatch(
          put_onboarding(st, failed_onb),
          onboarding_click("retry_failed", 0)
        )

      assert_failed_finish_worker(st_retry)
    end

    test "scoped Writer rollback keeps unrelated edit accepted during Finish and surfaces rollback errors" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      File.write!(config_path, "use Minga.Config\n")
      File.write!(gui_path, "use Minga.Config\nset :theme, :astrodark\n")

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      {:ok, gw} = ModelGateway.new("acme", base_url: "https://acme.example/v1")

      # Surface rollback failure when restoring config.exs fails after a post-credential hook error.
      ro_dir = Path.join(dir, "readonly")
      File.mkdir_p!(ro_dir)
      ro_config = Path.join(ro_dir, "config.exs")
      File.write!(ro_config, "use Minga.Config\n")
      ro_gui = Path.join(dir, "ro_gui.exs")

      ro_writer =
        start_supervised!({Writer, name: nil, path: ro_gui, debounce_ms: 10_000}, id: :ro_writer)

      assert is_pid(writer)

      assert {:error, _result, msg} =
               FinishRunner.run(
                 %{
                   config_path: ro_config,
                   gui_settings_path: ro_gui,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{
                     gateway: gw,
                     token: Secret.new("acme-token"),
                     discovered_ids: ["g1"]
                   }
                 },
                 writer_server: ro_writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts,
                 after_credential_hook: fn ->
                   # Make parent directory read-only so config restore fails.
                   File.chmod!(ro_dir, 0o555)
                   {:error, :simulated_hook_failure}
                 end
               )

      File.chmod!(ro_dir, 0o755)
      assert msg =~ "simulated_hook_failure"
      assert msg =~ "Rollback also failed"
    end

    test "edit-scoped :setup draft_options leaves untouched managed options out of Finish writes" do
      editor = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      initial = """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :cua)
      Elixir.Minga.Config.set(:theme, :astrodark)
      Elixir.Minga.Config.set(:font_family, "Fira Code")
      Elixir.Minga.Config.set(:font_size, 13)
      Elixir.Minga.Config.set(:font_ligatures, false)
      # END minga onboarding
      """

      File.write!(config_path, initial)
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st =
        open_step3(editor, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)

      draft = Onboarding.draft_options(current_onboarding(st))
      assert Map.keys(draft) == [:font_size]

      st = OnboardingCommands.finish(st, writer_server: writer, loader_server: nil, async?: false)
      assert current_onboarding(st).finish.apply_outcome == :applied

      updated_source = File.read!(config_path)
      assert updated_source =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert updated_source =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert updated_source =~ "Elixir.Minga.Config.set(:font_family, \"Fira Code\")"
      assert updated_source =~ "Elixir.Minga.Config.set(:font_size, 18)"
      assert updated_source =~ "Elixir.Minga.Config.set(:font_ligatures, false)"
    end

    test "source-order Apple precedence allows clearing later wizard directive and preserves loader fallback" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      # Earlier external directive before managed block must NOT block clearing wizard-owned apple:system.
      File.write!(config_path, """
      use Minga.Config
      set :agent_model, "anthropic:claude-sonnet-4"

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      # END minga onboarding
      """)

      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      ref = current_onboarding(st).apple_probe_ref
      assert_receive {:onboarding_apple_probe, ^ref, {:ok, 4096}}
      st = OnboardingCommands.handle_apple_probe(st, ref, {:ok, 4096})

      assert current_onboarding(st).apple_source_label == ""
      assert Onboarding.apple_can_toggle?(current_onboarding(st))

      # Toggle off and finish with a real reload that restores the earlier fallback.
      st =
        st
        |> OnboardingCommands.set_apple_intelligence(false)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn ->
            {:ok, _} = Options.set(opts, :agent_model, "anthropic:claude-sonnet-4")
            {:evaluated, :ok, nil, nil}
          end,
          async?: false
        )

      assert Options.get(opts, :agent_model) == "anthropic:claude-sonnet-4"
      assert current_onboarding(st).finish.apply_outcome == :applied
    end

    test "invalid gateway draft after verify blocks Finish and retains draft and validation error" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      registry = start_supervised!({InferenceRouteRegistry, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st =
        open_step3(initial,
          config_path: config_path,
          gui_settings_path: gui_path,
          route_registry: registry,
          credential_opts: cred_opts
        )
        |> OnboardingCommands.gateway_update({:set_name, "acme"})
        |> OnboardingCommands.gateway_update({:set_base_url, "https://acme.example/v1"})
        |> OnboardingCommands.gateway_update({:set_token, "tok"})
        |> OnboardingCommands.gateway_verify(
          credential_opts: cred_opts,
          route_registry: registry,
          verify_fun: fn _gw, _tok -> {:ok, ["m1"]} end
        )

      vref = current_onboarding(st).gateway_verify_ref
      fp = Onboarding.gateway_draft_fingerprint(current_onboarding(st))
      assert_receive {:onboarding_gateway_verify_result, ^vref, ^fp, {:ok, ["m1"]}}
      st = OnboardingCommands.handle_gateway_verify_result(st, vref, fp, {:ok, ["m1"]})

      # Break the verified gateway with an invalid manual model (max_output >= context_window).
      st =
        OnboardingCommands.gateway_update(
          st,
          {:upsert_manual_model, "bad-model", true, 4096, 8192}
        )

      st_blocked =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          route_registry: registry,
          credential_opts: cred_opts,
          async?: false
        )

      onb = current_onboarding(st_blocked)
      assert onb.finish.phase == :failed
      assert onb.finish.apply_outcome == :pending
      refute onb.finish.can_open_home?
      assert onb.gateway_name == "acme"
      assert onb.gateway_validation_error =~ "max_output"
      refute File.exists?(config_path)
    end

    test "changing normalized gateway URL clears draft bearer token and secrets stay sealed and redacted" do
      initial = step3_state()
      st = open_step3(initial)

      onb =
        current_onboarding(st)
        |> Onboarding.set_gateway_name("acme")
        |> Onboarding.set_gateway_base_url("https://acme.example/v1")
        |> Onboarding.set_gateway_token("super-secret-bearer")

      # Equivalent normalized URL retains the sealed token.
      same_url = Onboarding.set_gateway_base_url(onb, "https://ACME.example/v1/")
      assert Secret.non_empty?(same_url.gateway_token)

      # Inspect and Editor.format_status redact credential material.
      refute inspect(same_url) =~ "super-secret-bearer"

      st_with_tok = put_onboarding(st, same_url)
      status = MingaEditor.format_status(%{state: st_with_tok, message: :ok, reason: :normal})
      assert status.state == :redacted

      msg_status =
        MingaEditor.format_status(%{
          state: st,
          message:
            {:minga_input,
             {:gui_action, {:onboarding_api_key_save, "anthropic", "sk-ant-secret"}}},
          queue: [
            {:minga_input,
             {:gui_action, {:onboarding_gateway_update, {:set_token, "gw-tok-secret"}}}}
          ],
          reason: :normal
        })

      assert msg_status.message == :onboarding_redacted
      assert msg_status.queue == [:redacted]

      # Changing the endpoint clears the old draft token.
      changed_url = Onboarding.set_gateway_base_url(same_url, "https://other.example/v1")
      assert changed_url.gateway_token == nil

      # Undecodable frontend payloads never log raw bytes.
      fake_port = make_ref()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {:noreply, _state} =
            MingaEditor.Frontend.Manager.handle_info(
              {fake_port, {:data, <<0xFF, "sk-ant-raw-secret">>}},
              %{port: fake_port}
            )
        end)

      refute log =~ "sk-ant-raw-secret"
    end

    test "OAuth error projection uses fixed safe messages and sign-out failures keep :signed_in" do
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")

      {:ok, owner} =
        OAuthOwner.start_link(
          oauth_path: oauth_path,
          revoke_fun: fn _path -> {:error, :eacces} end
        )

      st = open_step3(initial, oauth_owner: owner)
      ref = make_ref()
      onb = Onboarding.set_oauth_waiting(current_onboarding(st), ref)
      failed = Onboarding.apply_oauth_result(onb, ref, {:error, "raw provider body secret=xyz"})
      assert failed.oauth_error == "ChatGPT sign-in failed. Please try again."
      refute failed.oauth_error =~ "secret=xyz"

      signed_in = %{current_onboarding(st) | oauth_status: :signed_in}
      st_signed = put_onboarding(st, signed_in)
      st_after = OnboardingCommands.oauth_sign_out(st_signed)
      assert current_onboarding(st_after).oauth_status == :signed_in
      assert current_onboarding(st_after).oauth_error =~ "Could not sign out"
    end

    test "Direct API key save and delete enforce the exact three advertised provider IDs" do
      initial = step3_state()
      dir = tmp_dir()
      cred_opts = [config_dir: dir]
      oauth_path = Path.join(dir, "oauth.json")
      File.write!(oauth_path, ~s({"openai-codex":{"access":"keep-me"}}))

      st = open_step3(initial, credential_opts: cred_opts, oauth_path: oauth_path)

      st =
        st
        |> OnboardingCommands.api_key_save("openrouter", "sk-or-test", credential_opts: cred_opts)
        |> OnboardingCommands.api_key_save("openai_codex", "sk-codex-test",
          credential_opts: cred_opts
        )
        |> OnboardingCommands.api_key_delete("openai_codex",
          credential_opts: Keyword.put(cred_opts, :oauth_path, oauth_path)
        )

      assert current_onboarding(st).saved_api_keys == []
      assert File.read!(oauth_path) =~ "keep-me"

      # Advertised providers still work.
      st =
        OnboardingCommands.api_key_save(st, "anthropic", "sk-ant-1234",
          credential_opts: cred_opts
        )

      assert [%{provider_id: "anthropic"}] = current_onboarding(st).saved_api_keys
      st = OnboardingCommands.api_key_delete(st, "anthropic", credential_opts: cred_opts)
      assert current_onboarding(st).saved_api_keys == []
    end

    test "concurrent config.exs edit during claim failure is preserved and rollback conflict is surfaced" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      cred_opts = [config_dir: dir]
      File.write!(config_path, "use Minga.Config\n")
      File.write!(gui_path, "use Minga.Config\nset :theme, :astrodark\n")

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      {:ok, gw} = ModelGateway.new("acme", base_url: "https://acme.example/v1")

      assert {:error, result, msg} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{
                     gateway: gw,
                     token: Secret.new("acme-token"),
                     discovered_ids: ["g1"]
                   }
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts,
                 after_credential_hook: fn ->
                   # Simulate an unrelated user edit written to config.exs while Finish ran.
                   existing = File.read!(config_path)
                   File.write!(config_path, existing <> "\nset :tab_width, 6\n")
                   {:error, :simulated_failure}
                 end
               )

      assert result.phase == :failed
      assert result.status_text == "Save failed; rollback needs review"
      refute result.can_retry?
      refute result.recovery_text =~ "previous config.exs and gui_settings.exs were preserved"
      assert result.recovery_text =~ "Review the files reported above"
      assert msg =~ "changed concurrently during Finish"
      assert File.read!(config_path) =~ "set :tab_width, 6"
      assert File.read!(gui_path) =~ "set :theme, :astrodark"
    end

    test "Apply-only Retry uses immutable saved options and rejects when config.exs changed on disk" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(16)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end,
          async?: false
        )

      assert current_onboarding(st).finish.apply_outcome == :rejected
      assert current_onboarding(st).saved_attempt.options == %{font_size: 16}

      # Mutate live draft AFTER Save succeeded; Retry must still apply 16, not 29.
      st_edited = OnboardingCommands.set_font_size(st, 29)
      assert current_onboarding(st_edited).font_size == 29

      st_applied =
        OnboardingCommands.retry_failed(st_edited,
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          async?: false
        )

      assert current_onboarding(st_applied).finish.apply_outcome == :applied
      assert Options.get(opts, :font_size) == 16

      # If config.exs changes on disk after Save, Apply-only Retry rejects.
      File.write!(config_path, File.read!(config_path) <> "\nset :tab_width, 8\n")

      st_conflict =
        OnboardingCommands.retry_failed(st_edited,
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          async?: false
        )

      assert current_onboarding(st_conflict).finish.phase == :failed
      assert current_onboarding(st_conflict).finish.recovery_text =~ "changed on disk"
    end

    test "conflict modal displacement cancels active OAuth and retains pending Finish notice" do
      initial = base_state(rendering: :disabled)
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      # Part A: Displacing during active OAuth cancels via serialized owner so late commit cannot write oauth.json.
      st =
        open_step3(initial,
          oauth_path: oauth_path,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.oauth_start(
          oauth_path: oauth_path,
          oauth_flow_fun: fn flow_opts ->
            send(test_pid, {:oauth_started, flow_opts[:operation_ref], flow_opts[:write_fun]})

            receive do
              {:connection_cancelled, _ref} -> {:error, :cancelled}
            after
              2_000 -> {:error, :timeout}
            end
          end
        )

      assert_receive {:oauth_started, oauth_ref, write_fun}
      owner = current_onboarding(st).oauth_owner
      assert is_reference(oauth_ref)
      assert is_pid(owner)
      mon = Process.monitor(owner)

      conflict_payload =
        MingaEditor.State.ModalOverlay.Conflict.new(
          st.workspace.buffers.active,
          "File changed on disk"
        )

      displaced =
        MingaEditor.Shell.Traditional.ModalWorkflow.open(st, {:conflict, conflict_payload})

      assert current_onboarding(displaced) == nil
      assert_receive {:DOWN, ^mon, :process, ^owner, :normal}
      assert catch_exit(write_fun.(%{access: "late", refresh: "r", expires: 1, account_id: "a"}))
      refute File.exists?(oauth_path)

      # Part B: Displacing during active Finish transfers ownership and still publishes notice on completion.
      st_fin =
        open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn ->
            receive do
              :finish_now -> {:evaluated, :ok, nil, nil}
            after
              2_000 -> {:rejected, "timeout"}
            end
          end
        )

      fin_ref = current_onboarding(st_fin).finish_ref
      assert is_reference(fin_ref)

      displaced_fin =
        MingaEditor.Shell.Traditional.ModalWorkflow.open(st_fin, {:conflict, conflict_payload})

      assert displaced_fin.interaction.pending_onboarding_finish.ref == fin_ref

      # Resolving the conflict and reopening Setup before the displaced worker settles rejects a second Finish.
      resolved_fin =
        MingaEditor.Shell.Traditional.ModalWorkflow.resolve_conflict(
          displaced_fin,
          conflict_payload.buffer
        )

      reopened_fin =
        open_step3(resolved_fin, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil)

      assert current_onboarding(reopened_fin).finish.status_text ==
               "Previous save still finishing"

      assert current_onboarding(reopened_fin).finish_ref == nil

      completed =
        OnboardingCommands.handle_finish_result(
          displaced_fin,
          fin_ref,
          {:ok,
           %Minga.RenderModel.UI.Onboarding.FinishResult{
             phase: :completed,
             apply_outcome: :applied
           }}
        )

      assert completed.interaction.pending_onboarding_finish == nil

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(completed) =~
               "Setup finished saving and applied"
    end

    test "Ordered input seals onboarding credentials and format_status redacts them under unrelated messages" do
      initial = step3_state()
      st = open_step3(initial)
      wait_key = {:parser, make_ref()}

      st_queued =
        st
        |> then(fn s ->
          order = s.interaction.ordered_input

          %{
            s
            | interaction: %{
                s.interaction
                | ordered_input: %{
                    order
                    | dispatching?: true
                  }
              }
          }
        end)
        |> MingaEditor.Input.Ordered.await(wait_key, 5_000, fn s, _r -> s end)
        |> MingaEditor.Input.Ordered.admit(
          {:gui_action, {:onboarding_api_key_save, "anthropic", "sk-ant-queued-secret"}},
          fn _e, s -> s end
        )
        |> MingaEditor.Input.Ordered.admit(
          {:gui_action, {:onboarding_gateway_update, {:set_token, "gw-queued-secret"}}},
          fn _e, s -> s end
        )

      assert MingaEditor.Input.Ordered.contains_sensitive?(st_queued.interaction.ordered_input)
      refute inspect(st_queued.interaction.ordered_input) =~ "sk-ant-queued-secret"
      refute inspect(st_queued.interaction.ordered_input) =~ "gw-queued-secret"

      status =
        MingaEditor.format_status(%{
          state: st_queued,
          message: :unrelated_ping,
          reason: :normal
        })

      assert status.state == :redacted
      refute inspect(status) =~ "sk-ant-queued-secret"
      refute inspect(status) =~ "gw-queued-secret"
    end

    test "Finish worker crash during Apply preserves config_saved? and Retry runs Apply-only" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st =
        open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn ->
            send(test_pid, {:apply_entered, self()})

            receive do
              :proceed -> {:evaluated, :ok, nil, nil}
            end
          end
        )

      assert_receive {:onboarding_finish_saved, saved_ref, saved_digest, saved_snap}
      assert saved_ref == current_onboarding(st).finish_ref
      assert_receive {:apply_entered, worker_pid}

      st_saved =
        OnboardingCommands.handle_finish_saved(st, saved_ref, saved_digest, saved_snap)

      assert current_onboarding(st_saved).config_saved?
      assert File.read!(config_path) =~ ":astrodark"

      Process.exit(worker_pid, :kill)
      assert_receive {:DOWN, mon_ref, :process, ^worker_pid, :killed}

      assert {:handled, st_down} =
               OnboardingCommands.handle_finish_down(st_saved, mon_ref, :killed)

      down_onb = current_onboarding(st_down)
      assert down_onb.config_saved?
      assert down_onb.finish.phase == :failed
      assert down_onb.finish.can_retry?
      assert down_onb.finish.can_continue_to_home?

      nav = OnboardingBuilder.build_model(down_onb, nil, :macos).nav
      assert nav.next_label == "Retry failed"

      st_retry =
        OnboardingCommands.retry_failed(st_down,
          writer_server: writer,
          loader_server: nil,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end
        )

      assert Onboarding.finish_running?(current_onboarding(st_retry))
      retry_ref = current_onboarding(st_retry).finish_ref

      assert_receive {:onboarding_finish_result, ^retry_ref, {:ok, %{apply_outcome: :applied}},
                      nil}
    end

    test "open_home/1 transitions to *home* even when a file tab was open behind Setup" do
      initial = base_state(content: "hello world", rendering: :disabled)
      assert initial.workspace.buffers.active != nil
      st = open_step3(initial)

      finished =
        Onboarding.set_finish_result(current_onboarding(st), %FinishResult{
          phase: :completed,
          apply_outcome: :applied,
          can_open_home?: true
        })

      home_state = st |> put_onboarding(finished) |> OnboardingCommands.open_home()

      assert current_onboarding(home_state) == nil
      assert home_state.workspace.buffers.active == nil
      assert MingaEditor.Input.EmptyState.showing_home?(home_state)
    end

    test "Ctrl-G dismissal cancels active OAuth and Editor death stops owned OAuthOwner" do
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")
      test_pid = self()

      # Part A: Ctrl-G routes through ModalWorkflow.dismiss and tears down OAuthOwner.
      st =
        open_step3(initial, oauth_path: oauth_path)
        |> OnboardingCommands.oauth_start(
          oauth_path: oauth_path,
          oauth_flow_fun: fn flow_opts ->
            send(test_pid, {:ctrl_g_oauth, flow_opts[:write_fun]})

            receive do
              {:connection_cancelled, _ref} -> {:error, :cancelled}
            after
              2_000 -> {:error, :timeout}
            end
          end
        )

      assert_receive {:ctrl_g_oauth, write_fun}
      owner = current_onboarding(st).oauth_owner
      mon = Process.monitor(owner)

      dismissed = MingaEditor.Shell.Traditional.ModalWorkflow.dismiss(st)
      assert current_onboarding(dismissed) == nil
      assert_receive {:DOWN, ^mon, :process, ^owner, :normal}
      assert catch_exit(write_fun.(%{access: "late", refresh: "r", expires: 1, account_id: "a"}))
      refute File.exists?(oauth_path)

      # Part B: Editor process exit stops the owned OAuthOwner automatically.
      fake_editor = spawn(fn -> receive do: (:stop -> :ok) end)

      st_dead =
        open_step3(initial, oauth_path: oauth_path)
        |> OnboardingCommands.oauth_start(
          oauth_path: oauth_path,
          editor_pid: fake_editor,
          oauth_flow_fun: fn flow_opts ->
            send(test_pid, {:editor_death_oauth, flow_opts[:write_fun]})

            receive do
              {:connection_cancelled, _ref} -> {:error, :cancelled}
            after
              2_000 -> {:error, :timeout}
            end
          end
        )

      assert_receive {:editor_death_oauth, write_fun2}
      owner2 = current_onboarding(st_dead).oauth_owner
      mon2 = Process.monitor(owner2)

      send(fake_editor, :stop)
      assert_receive {:DOWN, ^mon2, :process, ^owner2, :normal}
      assert catch_exit(write_fun2.(%{access: "late", refresh: "r", expires: 1, account_id: "a"}))
      refute File.exists?(oauth_path)
    end

    test "Frontend.Manager.format_status/1 redacts raw 0xA8 and 0xAB kind-2 credential frames" do
      op_gui = Opcodes.gui_action()
      op_api = Opcodes.gui_action_onboarding_api_key_save()
      op_gw = Opcodes.gui_action_onboarding_gateway_update()
      fake_port = make_ref()

      api_frame = <<op_gui, op_api, 9::8, "anthropic", 13::16, "sk-ant-secret">>
      gw_frame = <<op_gui, op_gw, 2::8, 12::16, "gw-tok-value">>
      normal_msg = {:ready, 80, 24, 0, :boot}

      api_status =
        MingaEditor.Frontend.Manager.format_status(%{
          message: {fake_port, {:data, api_frame}},
          queue: [{fake_port, {:data, gw_frame}}, normal_msg],
          log: ["old log"],
          reason: :boom
        })

      assert api_status.message == :redacted_credential_frame
      assert api_status.queue == [:redacted_credential_frame, normal_msg]
      assert api_status.log == :redacted
      refute inspect(api_status) =~ "sk-ant-secret"
      refute inspect(api_status) =~ "gw-tok-value"

      normal_status =
        MingaEditor.Frontend.Manager.format_status(%{
          message: normal_msg,
          queue: [],
          log: [],
          reason: :normal
        })

      assert normal_status.message == normal_msg

      # Live Manager seals decoded credentials before broadcasting and hides raw secret bytes
      # from both Process.info/2 (sensitive flag) and :sys.get_status/1.
      fake_port_proc = spawn(fn -> receive do: (:stop -> :ok) end)

      manager =
        start_supervised!(
          {MingaEditor.Frontend.Manager,
           name: nil,
           port_mode: :connected,
           renderer_path: "unused",
           port_opener: fn _spec, _opts -> fake_port_proc end,
           port_commander: fn _port, _data, _opts -> true end}
        )

      :ok = MingaEditor.Frontend.Manager.subscribe(manager)
      :ok = :sys.suspend(manager)
      send(manager, {fake_port_proc, {:data, api_frame}})
      send(manager, {fake_port_proc, {:data, gw_frame}})

      # Because Manager sets Process.flag(:sensitive, true), OTP omits mailbox contents from diagnostics.
      assert Process.info(manager, :messages) == {:messages, []}
      refute inspect(:sys.get_status(manager)) =~ "sk-ant-secret"
      refute inspect(:sys.get_status(manager)) =~ "gw-tok-value"
      :ok = :sys.resume(manager)

      assert_receive {:minga_input,
                      {:gui_action, {:onboarding_api_key_save, "anthropic", api_sec}}}

      assert Secret.non_empty?(api_sec)
      refute inspect(api_sec) =~ "sk-ant-secret"

      assert_receive {:minga_input,
                      {:gui_action, {:onboarding_gateway_update, {:set_token, gw_sec}}}}

      assert Secret.non_empty?(gw_sec)
      refute inspect(gw_sec) =~ "gw-tok-value"

      sys_status = :sys.get_status(manager)
      refute inspect(sys_status) =~ "sk-ant-secret"
      refute inspect(sys_status) =~ "gw-tok-value"

      # OAuth worker sanitizes raw provider error strings to :failed before sending to Editor.
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")

      st =
        open_step3(initial, oauth_path: oauth_path)
        |> OnboardingCommands.oauth_start(
          oauth_path: oauth_path,
          oauth_flow_fun: fn _flow_opts -> {:error, "raw provider Bearer xyz"} end
        )

      oauth_ref = current_onboarding(st).oauth_ref
      assert_receive {:onboarding_oauth_result, ^oauth_ref, {:error, :failed}}
      send(fake_port_proc, :stop)
    end

    test "physical Ctrl-G restores unsaved preview via Onboarding cancel command" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :font_size, 13)
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st)
        |> OnboardingCommands.set_font_size(21)

      assert Options.get(opts, :font_size) == 21

      # Route physical Ctrl-G through Interrupt (the global shortcut path).
      ctrl_mod = MingaEditor.Frontend.Protocol.mod_ctrl()
      assert {:handled, after_ctrl_g} = MingaEditor.Input.Interrupt.handle_key(st, ?g, ctrl_mod)
      assert current_onboarding(after_ctrl_g) == nil
      assert Options.get(opts, :font_size) == 13
    end

    test "Enter and finish/2 refuse starting a new Save after a rollback conflict disables Retry" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st =
        open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_theme(:astrodark)

      conflict_result = %Minga.RenderModel.UI.Onboarding.FinishResult{
        phase: :failed,
        apply_outcome: :pending,
        status_text: "Save failed; rollback needs review",
        recovery_text: "config.exs changed concurrently during Finish.",
        can_retry?: false,
        can_open_home?: false,
        can_continue_to_home?: false
      }

      st_conflict =
        put_onboarding(st, Onboarding.set_finish_result(current_onboarding(st), conflict_result))

      assert {:handled, after_enter} = OnboardingInput.handle_key(st_conflict, 13, 0)
      assert current_onboarding(after_enter).finish_ref == nil
      assert current_onboarding(after_enter).finish.phase == :failed
      refute File.exists?(config_path)

      after_finish =
        OnboardingCommands.finish(st_conflict, writer_server: writer, loader_server: nil)

      assert current_onboarding(after_finish).finish_ref == nil
      refute File.exists?(config_path)
    end

    test "successful Finish projects effective values from real Loader instead of overriding after.exs" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      after_path = Path.join(minga_dir, "after.exs")
      File.write!(config_path, "use Minga.Config\n")
      File.write!(after_path, "use Minga.Config\nset :font_size, 22\n")

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: loader,
          async?: false
        )

      assert current_onboarding(st).finish.apply_outcome == :applied
      assert Options.get(opts, :font_size) == 22
      assert st.appearance.font_size_override == nil
    end

    test "OAuthOwner.cancel/2 preserves :signed_in when commit completed before Cancel ran" do
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")

      {:ok, owner} =
        OAuthOwner.start_link(
          oauth_path: oauth_path,
          write_fun: fn _secret, _path -> :ok end
        )

      st = open_step3(initial, oauth_owner: owner)
      {:ok, ref} = OAuthOwner.begin(owner)
      assert :ok = OAuthOwner.commit_oauth(owner, ref, Secret.new(%{access: "ok"}))

      assert :already_committed = OAuthOwner.cancel(owner, ref)

      st_waiting = put_onboarding(st, Onboarding.set_oauth_waiting(current_onboarding(st), ref))
      st_after = OnboardingCommands.oauth_cancel(st_waiting)
      assert current_onboarding(st_after).oauth_status == :signed_in
      assert current_onboarding(st_after).oauth_ref == nil
    end

    test "reopening Setup while Finish is running keeps the active Finish reference and blocks a second worker" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{initial | interaction: %{initial.interaction | options_server: opts}}
      st = open_step3(st, config_path: config_path, gui_settings_path: gui_path)

      st_running =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          notify_pid: test_pid,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn ->
            send(test_pid, {:first_apply_entered, self()})

            receive do
              :release_first_apply -> {:evaluated, :ok, nil, nil}
            after
              Minga.Test.Call.timeout() -> exit(:release_timeout)
            end
          end,
          async?: true
        )

      first_ref = current_onboarding(st_running).finish_ref
      assert is_reference(first_ref)
      assert_receive {:first_apply_entered, worker_pid}
      assert_receive {:onboarding_finish_saved, ^first_ref, _digest, _snapshot}

      st_reopened = open_step3(st_running, config_path: config_path, gui_settings_path: gui_path)
      assert current_onboarding(st_reopened).finish_ref == first_ref
      assert Onboarding.finish_running?(current_onboarding(st_reopened))

      second_caller =
        Task.async(fn ->
          receive do
            :attempt_finish ->
              OnboardingCommands.finish(st_reopened,
                writer_server: writer,
                loader_server: nil,
                notify_pid: test_pid,
                restart_reason_fun: fn _src -> nil end,
                async?: true
              )
          end
        end)

      trace = :trace.session_create(__MODULE__, self(), [])

      try do
        caller_pid = second_caller.pid
        assert 1 == :trace.process(trace, caller_pid, true, [:procs])
        send(caller_pid, :attempt_finish)
        assert Task.await(second_caller, Minga.Test.Call.timeout()) == st_reopened
        delivered = :erlang.trace_delivered(caller_pid)
        assert_receive {:trace_delivered, ^caller_pid, ^delivered}
        refute_received {:trace, ^caller_pid, :spawn, _, _}
      after
        :trace.session_destroy(trace)
        send(worker_pid, :release_first_apply)
      end

      assert_receive {:onboarding_finish_result, ^first_ref, {:ok, %{apply_outcome: :applied}},
                      _result_digest}
    end

    test "Continue to Home reconciles live appearance instead of keeping an unsaved post-save preview" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      Options.set(opts, :font_size, 13)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end,
          async?: false
        )

      assert current_onboarding(st).finish.apply_outcome == :rejected
      assert File.read!(config_path) =~ "font_size, 18"

      st_preview = OnboardingCommands.set_font_size(st, 31)
      refute Options.get(opts, :font_size) == 31

      st_home = OnboardingCommands.open_home(st_preview)
      assert Options.get(opts, :font_size) == 13
      assert st_home.appearance.font_size_override == nil
      assert File.read!(config_path) =~ "font_size, 18"
    end

    test "delayed oauth_cancel after sign-in completed keeps :signed_in status" do
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")

      {:ok, owner} =
        OAuthOwner.start_link(
          oauth_path: oauth_path,
          write_fun: fn _secret, _path -> :ok end
        )

      st = open_step3(initial, oauth_owner: owner)
      {:ok, ref} = OAuthOwner.begin(owner)
      assert :ok = OAuthOwner.commit_oauth(owner, ref, Secret.new(%{access: "ok"}))

      st_signed_in =
        st
        |> put_onboarding(Onboarding.set_oauth_waiting(current_onboarding(st), ref))
        |> OnboardingCommands.handle_oauth_result(ref, :ok)

      assert current_onboarding(st_signed_in).oauth_status == :signed_in

      st_after = OnboardingCommands.oauth_cancel(st_signed_in)
      assert current_onboarding(st_after).oauth_status == :signed_in
      assert current_onboarding(st_after).oauth_ref == nil
    end

    test "physical Ctrl-G after Save and rejected Apply preserves the saved-on-disk notice" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end,
          async?: false
        )

      assert current_onboarding(st).config_saved? == true
      assert current_onboarding(st).finish.apply_outcome == :rejected

      st_after = MingaEditor.Input.Router.dispatch(st, ?g, 0x02)
      assert current_onboarding(st_after) == nil

      assert st_after.shell_runtime.state.notice.message =~
               "Setup choices remain saved in #{config_path}"
    end

    test "Continue to Home keeps Loader-applied settings on partial reload from failing after.exs" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      after_path = Path.join(minga_dir, "after.exs")
      File.write!(config_path, "use Minga.Config\nset :font_size, 22\n")

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      assert Options.get(opts, :font_size) == 22

      File.write!(after_path, "raise \"boom in after.exs\"\n")

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: loader,
          async?: false
        )

      assert current_onboarding(st).finish.apply_outcome == :partially_applied
      assert Options.get(opts, :font_size) == 18

      st_preview = OnboardingCommands.set_font_size(st, 31)
      assert Options.get(opts, :font_size) == 18

      st_home = OnboardingCommands.open_home(st_preview)
      assert Options.get(opts, :font_size) == 18
      assert st_home.appearance.font_size_override == nil
    end

    test "footer and Enter match FinishResult for nonretryable rollback conflicts and allowed Continue to Home" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      st = open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
      st = OnboardingCommands.select_step(st, :ai)

      nonretryable_conflict = %Minga.RenderModel.UI.Onboarding.FinishResult{
        phase: :failed,
        apply_outcome: :pending,
        status_text: "Save failed; manual review needed",
        recovery_text: "config.exs changed during rollback.",
        restart_summary: "",
        can_retry?: false,
        can_open_home?: false,
        can_continue_to_home?: false
      }

      st_conflict =
        put_onboarding(
          st,
          Onboarding.set_finish_result(current_onboarding(st), nonretryable_conflict)
        )

      model_conflict = build_onboarding_model(st_conflict)
      refute model_conflict.nav.can_next?
      assert model_conflict.nav.next_label == ""

      assert {:handled, after_enter_conflict} = OnboardingInput.handle_key(st_conflict, 13, 0)
      assert current_onboarding(after_enter_conflict).finish_ref == nil

      continue_only = %Minga.RenderModel.UI.Onboarding.FinishResult{
        phase: :failed,
        apply_outcome: :rejected,
        status_text: "Saved for next launch",
        recovery_text: "Reload rejected; continue to Home and restart.",
        restart_summary: "",
        can_retry?: false,
        can_open_home?: false,
        can_continue_to_home?: true
      }

      st_continue =
        put_onboarding(
          st,
          %{
            Onboarding.set_finish_result(current_onboarding(st), continue_only)
            | config_saved?: true
          }
        )

      model_continue = build_onboarding_model(st_continue)
      assert model_continue.nav.can_next?
      assert model_continue.nav.next_label == "Continue to Home"

      assert {:handled, after_enter_home} = OnboardingInput.handle_key(st_continue, 13, 0)
      assert current_onboarding(after_enter_home) == nil
    end

    test "reopening Setup while OAuth sign-in is waiting keeps the existing wizard and owner" do
      initial = step3_state()
      dir = tmp_dir()
      oauth_path = Path.join(dir, "oauth.json")

      {:ok, owner} =
        OAuthOwner.start_link(
          oauth_path: oauth_path,
          write_fun: fn _secret, _path -> :ok end
        )

      st = open_step3(initial, oauth_owner: owner)
      {:ok, ref} = OAuthOwner.begin(owner)
      st_waiting = put_onboarding(st, Onboarding.set_oauth_waiting(current_onboarding(st), ref))

      st_reopened = open_step3(st_waiting, config_path: Path.join(dir, "other.exs"))
      assert current_onboarding(st_reopened).oauth_status == :waiting
      assert current_onboarding(st_reopened).oauth_ref == ref
      assert current_onboarding(st_reopened).oauth_owner == owner

      assert :ok = OAuthOwner.commit_oauth(owner, ref, Secret.new(%{access: "ok"}))
      st_done = OnboardingCommands.handle_oauth_result(st_reopened, ref, :ok)
      assert current_onboarding(st_done).oauth_status == :signed_in
    end

    test "editing a manual gateway model invalidates an in-flight Verify result" do
      initial = step3_state()
      st = open_step3(initial)

      ref = make_ref()

      onb =
        current_onboarding(st)
        |> Onboarding.set_gateway_name("acme")
        |> Onboarding.set_gateway_base_url("https://gw.example.com/v1")
        |> Onboarding.set_gateway_token("gw-secret")
        |> Onboarding.start_gateway_verify(ref)

      fp = Onboarding.gateway_draft_fingerprint(onb)
      edited = Onboarding.upsert_gateway_manual_model(onb, "manual-1", true, 32_768, 4_096)

      assert edited.gateway_verify_status == :idle
      assert edited.gateway_verify_ref == nil
      refute Onboarding.gateway_draft_fingerprint(edited) == fp

      after_late = Onboarding.apply_gateway_verify_result(edited, ref, fp, {:ok, ["m1"]})
      assert after_late.gateway_verify_status == :idle
      assert after_late.gateway_discovered_models == []
    end

    test "real Loader loading apple:system from trusted .minga.exs sets Apple toggle and source" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      project_dir = Path.join(dir, "trusted_project")
      File.mkdir_p!(minga_dir)
      File.mkdir_p!(project_dir)
      System.cmd("git", ["init", "-q"], cd: project_dir)

      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      project_config = Path.join(project_dir, ".minga.exs")
      File.write!(config_path, "use Minga.Config\n")
      File.write!(project_config, "use Minga.Config\nset :agent_model, \"apple:system\"\n")

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil,
           config_home: dir,
           options_server: opts,
           keymap_server: keymap,
           project_root: project_dir}
        )

      assert Options.get(opts, :agent_model) == "apple:system"

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st_open =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path,
          loader_server: loader
        )

      assert current_onboarding(st_open).apple_selected? == true
      assert current_onboarding(st_open).apple_source_label == "Set in .minga.exs"
    end

    test "Cancel, Escape, Ctrl-G, and Continue to Home preserve Loader-applied settings after partial Apply" do
      {st_saved, opts, config_path} = save_font_through_loader(:setup, :partially_applied)

      for exit_action <- [:cancel, :escape, :ctrl_g, :open_home] do
        st_after =
          case exit_action do
            :cancel -> OnboardingCommands.cancel(st_saved)
            :escape -> elem(OnboardingInput.handle_key(st_saved, 27, 0), 1)
            :ctrl_g -> MingaEditor.Input.Router.dispatch(st_saved, ?g, 0x02)
            :open_home -> OnboardingCommands.open_home(st_saved)
          end

        assert current_onboarding(st_after) == nil
        assert Options.get(opts, :font_size) == 18
        assert st_after.appearance.font_size_override == nil
        assert File.read!(config_path) =~ "font_size, 18"
      end
    end

    test "removing a managed Claude Code extension reports removal rather than activation" do
      initial = step3_state()
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      decl =
        Minga.Config.OnboardingExtensions.format_declaration(
          :claude_bridge,
          hex: "minga_claude_bridge",
          app: :minga_claude_bridge,
          version: "~> 0.1"
        )

      File.write!(
        config_path,
        """
        use Minga.Config

        # BEGIN minga onboarding
        #{decl}
        # END minga onboarding
        """
      )

      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st_done =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.toggle_ai_plugin(:claude_bridge, false)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga."
          end,
          async?: false
        )

      refute File.read!(config_path) =~ "claude_bridge"
      summary = current_onboarding(st_done).finish.restart_summary
      assert summary =~ "finish removing Claude Code"
      refute summary =~ "activate"
    end

    test "hosted default in config.exs without a managed block leaves Apple toggle unlocked" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      File.write!(
        config_path,
        "use Minga.Config\nset :agent_model, \"anthropic:claude-sonnet-4\"\n"
      )

      initial = step3_state()
      probe_ref = make_ref()

      st_open =
        open_step3(initial,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> put_onboarding(%{
          current_onboarding(
            open_step3(initial,
              platform: :macos,
              config_path: config_path,
              gui_settings_path: gui_path
            )
          )
          | apple_probe_ref: probe_ref,
            apple_status: :checking
        })
        |> OnboardingCommands.handle_apple_probe(probe_ref, {:ok, 4096})

      assert Onboarding.apple_can_toggle?(current_onboarding(st_open))
      assert current_onboarding(st_open).apple_source_label == ""

      st_enabled =
        st_open
        |> OnboardingCommands.set_apple_intelligence(true)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:agent_model, \"apple:system\")"

      st_disabled =
        open_step3(st_enabled,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_apple_intelligence(false)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      contents = File.read!(config_path)
      assert contents =~ "anthropic:claude-sonnet-4"
      refute contents =~ "apple:system"
      assert current_onboarding(st_disabled).finish.phase == :completed
    end

    test "Finish blocks unverified and verifying gateway drafts without dropping them" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      st = open_step3(initial, config_path: config_path, gui_settings_path: gui_path)

      onb_verifying =
        current_onboarding(st)
        |> Onboarding.set_gateway_name("acme")
        |> Onboarding.set_gateway_base_url("https://gw.example.com/v1")
        |> Onboarding.set_gateway_token("gw-secret")
        |> Onboarding.start_gateway_verify(make_ref())

      st_verifying =
        put_onboarding(st, onb_verifying)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st_verifying).finish.phase == :failed
      assert current_onboarding(st_verifying).gateway_name == "acme"
      assert current_onboarding(st_verifying).finish.recovery_text =~ "verification"
      refute File.exists?(config_path)

      onb_unverified = %{onb_verifying | gateway_verify_status: :idle, gateway_verify_ref: nil}

      st_unverified =
        put_onboarding(st, onb_unverified)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st_unverified).finish.phase == :failed
      assert current_onboarding(st_unverified).gateway_name == "acme"
      assert current_onboarding(st_unverified).finish.recovery_text =~ "Verify"
      refute File.exists?(config_path)
    end

    test "repeated finish/2 after a successful Save is ignored and preserves Apply recovery state" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st =
        open_step3(initial, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end,
          async?: false
        )

      saved_result = current_onboarding(st).finish
      assert current_onboarding(st).config_saved? == true
      assert saved_result.apply_outcome == :rejected

      st_repeated =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          reload_fun: fn -> flunk("repeated finish/2 must not re-run Save/Apply") end,
          async?: false
        )

      assert current_onboarding(st_repeated).finish == saved_result
      assert current_onboarding(st_repeated).config_saved? == true
    end

    test "OnboardingWriter.write_with_outcome rejects concurrent modification without overwriting" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      File.write!(config_path, "use Minga.Config\nset :tab_width, 2\n")

      {:ok, _target_info, snap} = Minga.Config.OnboardingWriter.snapshot_with_target(config_path)
      File.write!(config_path, "use Minga.Config\nset :tab_width, 8\n")

      assert {:error, :write_target_changed} =
               Minga.Config.OnboardingWriter.write_with_outcome(
                 %{font_size: 16},
                 path: config_path,
                 mode: :managed,
                 expected_snapshot: snap
               )

      assert File.read!(config_path) =~ "set :tab_width, 8"
    end

    test "first-run Cancel and Skip preserve Loader-applied settings after Save" do
      for {mode, exits} <- [
            {:applied, [&OnboardingCommands.cancel/1]},
            {:partially_applied, [&OnboardingCommands.cancel/1, &OnboardingCommands.skip/1]}
          ] do
        {st_saved, opts, config_path} = save_font_through_loader(:first_run, mode)

        for exit <- exits do
          st_after = exit.(st_saved)
          assert current_onboarding(st_after) == nil
          assert Options.get(opts, :font_size) == 18
          assert st_after.appearance.font_size_override == nil
          assert File.read!(config_path) =~ "font_size, 18"
        end
      end
    end

    test "early Finish while verifying does not stick gateway_validation_error after Verify succeeds" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      ref = make_ref()

      st = open_step3(initial, config_path: config_path, gui_settings_path: gui_path)

      onb_verifying =
        current_onboarding(st)
        |> Onboarding.set_gateway_name("acme")
        |> Onboarding.set_gateway_base_url("https://gw.example.com/v1")
        |> Onboarding.set_gateway_token("gw-secret")
        |> Onboarding.start_gateway_verify(ref)

      fp = Onboarding.gateway_draft_fingerprint(onb_verifying)

      st_blocked =
        put_onboarding(st, onb_verifying)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st_blocked).finish.phase == :failed
      assert current_onboarding(st_blocked).gateway_validation_error == ""

      st_verified =
        OnboardingCommands.handle_gateway_verify_result(st_blocked, ref, fp, {:ok, ["m1"]})

      assert current_onboarding(st_verified).gateway_verify_status == :verified
      assert current_onboarding(st_verified).gateway_validation_error == ""

      st_done =
        OnboardingCommands.finish(st_verified,
          writer_server: writer,
          loader_server: nil,
          credential_opts: [config_dir: dir],
          route_registry: nil,
          async?: false
        )

      assert current_onboarding(st_done).finish.phase == :completed
      assert File.read!(config_path) =~ "model_gateway"
    end

    test "plan_source rejects duplicate model_gateway declaration in merge snapshot" do
      {:ok, gw} = MingaAgent.ModelGateway.new("acme", base_url: "https://gw.example.com/v1")

      existing = """
      use Minga.Config
      model_gateway(:acme, base_url: "https://old.example.com/v1")
      """

      assert {:error, {:duplicate_gateway, "acme"}} =
               Minga.Config.OnboardingWriter.plan_source(existing, %{new_gateway: gw})
    end

    test "async Finish completion preserves submitted options from saved milestone over later draft edits" do
      initial = step3_state()
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        open_step3(initial,
          config_path: config_path,
          gui_settings_path: gui_path,
          available_fonts: ["JetBrains Mono", "Fira Code"]
        )
        |> OnboardingCommands.set_font_family("JetBrains Mono")

      ref = make_ref()
      submitted = %{font_family: "JetBrains Mono"}
      digest = :crypto.hash(:sha256, "saved-font-a")

      saved_snapshot = %{
        config_path: config_path,
        digest: nil,
        options: submitted,
        clear_options: [],
        changed_extensions: [],
        added_extensions: [],
        removed_extensions: [],
        gateway_saved?: false
      }

      st_running = put_onboarding(st, Onboarding.set_finish_running(current_onboarding(st), ref))
      st_saved = OnboardingCommands.handle_finish_saved(st_running, ref, digest, saved_snapshot)

      # Mutate live draft after Save milestone arrived.
      st_mutated = OnboardingCommands.set_font_family(st_saved, "Fira Code")

      result = %Minga.RenderModel.UI.Onboarding.FinishResult{
        phase: :completed,
        apply_outcome: :applied,
        status_text: "Setup saved",
        recovery_text: "",
        restart_summary: "",
        can_retry?: false,
        can_open_home?: true,
        can_continue_to_home?: false
      }

      st_done =
        OnboardingCommands.handle_finish_result(st_mutated, ref, {:ok, result}, [], digest)

      assert current_onboarding(st_done).saved_attempt.options == %{font_family: "JetBrains Mono"}
      assert current_onboarding(st_done).saved_attempt.digest == digest
    end

    test "Loader.reload_outcome/3 rejects when config.exs changed before reload evaluation" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      File.write!(config_path, "use Minga.Config\nset :font_size, 16\n")
      expected_digest = :crypto.hash(:sha256, File.read!(config_path))

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      assert Options.get(opts, :font_size) == 16
      File.write!(config_path, "use Minga.Config\nset :font_size, 29\n")

      assert {:rejected, msg} =
               Minga.Config.Loader.reload_outcome(loader, :same, expected_digest)

      assert msg =~ "changed on disk before reload"
      assert Options.get(opts, :font_size) == 16
    end

    test "sticky loader_applied? preserves prior Apply effect across a rejected Retry and Continue to Home" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      after_path = Path.join(minga_dir, "after.exs")
      File.write!(config_path, "use Minga.Config\nset :font_size, 22\n")

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      File.write!(after_path, "raise \"boom in after.exs\"\n")
      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st_partial =
        open_step3(st, config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.set_font_size(18)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: loader,
          async?: false
        )

      assert current_onboarding(st_partial).loader_applied? == true
      assert Options.get(opts, :font_size) == 18

      File.write!(config_path, File.read!(config_path) <> "# edited\n")

      st_retry =
        OnboardingCommands.retry_failed(st_partial,
          writer_server: writer,
          loader_server: loader,
          async?: false
        )

      assert current_onboarding(st_retry).finish.apply_outcome == :rejected
      assert current_onboarding(st_retry).loader_applied? == true

      st_home = OnboardingCommands.open_home(st_retry)
      assert Options.get(opts, :font_size) == 18
      assert st_home.appearance.font_size_override == nil
    end

    test "after.exs setting apple:system through a variable shows Apple Intelligence checked and locked" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      after_path = Path.join(minga_dir, "after.exs")
      File.write!(config_path, "use Minga.Config\n")

      File.write!(
        after_path,
        "use Minga.Config\nchosen = \"apple:system\"\nset :agent_model, chosen\n"
      )

      opts = start_supervised!({Options, name: nil})
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      _loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      assert Options.get(opts, :agent_model) == "apple:system"

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st_open =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      assert current_onboarding(st_open).apple_selected? == true
      assert current_onboarding(st_open).apple_source_label == "Set in after.exs"
      refute Onboarding.apple_can_toggle?(current_onboarding(st_open))
    end

    test "Loader rejects initial Finish reload and Retry before restart admission when config changed concurrently" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")

      File.write!(config_path, "use Minga.Config\nset :font_size, 18\n")

      {:ok, opts} = start_supervised({Minga.Config.Options, name: nil})
      {:ok, keymap} = start_supervised({Minga.Keymap.Active, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      # Replace config.exs with a font change right before Loader evaluates expected digest.
      saved_source = "use Minga.Config\nset :font_size, 18\n"
      saved_digest = :crypto.hash(:sha256, saved_source)
      File.write!(config_path, "use Minga.Config\nset :font_size, 24\n")

      assert {:rejected, msg} = Minga.Config.Loader.reload_outcome(loader, :same, saved_digest)
      assert msg =~ "changed on disk"
      assert Options.get(opts, :font_size) == 18

      # Replace config.exs with a new extension declaration -> still rejected (not Saved for next launch).
      File.write!(
        config_path,
        "use Minga.Config\nextension :claude_bridge, hex: \"~> 0.2.1\"\n"
      )

      assert {:rejected, ext_msg} =
               Minga.Config.Loader.reload_outcome(loader, :same, saved_digest)

      assert ext_msg =~ "changed on disk"

      # Retry apply_saved also rejects with revision mismatch rather than Saved for next launch.
      assert {:error, retry_res, _reason} =
               FinishRunner.apply_saved(
                 %{config_path: config_path, expected_digest: saved_digest},
                 loader_server: loader
               )

      assert retry_res.apply_outcome == :rejected
      assert is_pid(writer)
    end

    test "real Loader stage tracking locks conditional after.exs apple:system and unlocks wizard-owned managed apple:system" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      after_path = Path.join(minga_dir, "after.exs")

      File.write!(config_path, "use Minga.Config\n")

      File.write!(
        after_path,
        ~s|use Minga.Config\nif true do\n  set :agent_model, "apple:system"\nend\n|
      )

      {:ok, opts} = start_supervised({Minga.Config.Options, name: nil})
      {:ok, keymap} = start_supervised({Minga.Keymap.Active, name: nil})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      opened =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path,
          loader_server: loader
        )

      assert current_onboarding(opened).apple_selected?
      assert current_onboarding(opened).apple_source_label == "Set in after.exs"

      # Now remove after.exs; put a variable-assigned hosted default before a wizard-owned managed block.
      File.rm!(after_path)

      File.write!(config_path, """
      use Minga.Config
      default_model = "anthropic:claude-sonnet-4"
      set :agent_model, default_model

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      # END minga onboarding
      """)

      assert :ok = Minga.Config.Loader.reload(loader)
      assert Minga.Config.Loader.agent_model_source(loader) == :config_managed

      reopened =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path,
          loader_server: loader
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      assert_receive {:onboarding_apple_probe, ref, {:ok, 4096}}
      reopened = OnboardingCommands.handle_apple_probe(reopened, ref, {:ok, 4096})

      assert current_onboarding(reopened).apple_selected?
      assert current_onboarding(reopened).apple_source_label == ""
      assert Onboarding.apple_can_toggle?(current_onboarding(reopened))

      unchecked = OnboardingCommands.set_apple_intelligence(reopened, false)
      refute current_onboarding(unchecked).apple_selected?
    end

    test "real Loader and InferenceRouteRegistry load Apple default and verified gateway after Finish" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")

      {:ok, opts} = start_supervised({Minga.Config.Options, name: nil})
      {:ok, keymap} = start_supervised({Minga.Keymap.Active, name: nil})
      {:ok, registry} = start_supervised({InferenceRouteRegistry, name: nil})
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil,
           config_home: dir,
           options_server: opts,
           keymap_server: keymap,
           gateway_registry: registry}
        )

      initial = base_state(rendering: :disabled)
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      st =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path,
          loader_server: loader,
          route_registry: registry,
          credential_opts: [config_dir: dir]
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      assert_receive {:onboarding_apple_probe, apple_ref, {:ok, 4096}}

      st =
        st
        |> OnboardingCommands.handle_apple_probe(apple_ref, {:ok, 4096})
        |> OnboardingCommands.set_apple_intelligence(true)
        |> OnboardingCommands.gateway_update({:set_name, "corp"})
        |> OnboardingCommands.gateway_update({:set_base_url, "https://corp.example/v1"})
        |> OnboardingCommands.gateway_update({:set_token, "tok-corp"})
        |> OnboardingCommands.gateway_verify(
          credential_opts: [config_dir: dir],
          route_registry: registry,
          verify_fun: fn _gw, _sec -> {:ok, ["corp-model-1"]} end
        )

      assert_receive {:onboarding_gateway_verify_result, vref, fp, {:ok, ["corp-model-1"]}}

      st =
        st
        |> OnboardingCommands.handle_gateway_verify_result(vref, fp, {:ok, ["corp-model-1"]})
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: loader,
          route_registry: registry,
          credential_opts: [config_dir: dir],
          async?: false
        )

      assert current_onboarding(st).finish.apply_outcome == :applied
      assert Options.get(opts, :agent_model) == "apple:system"
      assert {:ok, _entry} = InferenceRouteRegistry.lookup(registry, "gateway-corp")

      # Verify Open Home actually activates *home* with the saved model/route available.
      home_st = OnboardingCommands.open_home(st)
      assert current_onboarding(home_st) == nil
      assert home_st.workspace.buffers.active == nil
      assert Options.get(opts, :agent_model) == "apple:system"
      assert {:ok, _entry} = InferenceRouteRegistry.lookup(registry, "gateway-corp")
    end

    test "Finish rejects instead of reporting saved_for_next_launch when config.exs is replaced at the Save milestone" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      {outcome, _digest} =
        FinishRunner.run_with_digest(
          %{
            config_path: config_path,
            gui_settings_path: gui_path,
            changes: %{options: %{font_size: 18}, add_extensions: [:claude_bridge]},
            overlay_keys: [:font_size],
            added_extensions: [:claude_bridge]
          },
          writer_server: writer,
          loader_server: nil,
          on_saved_fun: fn _digest -> File.rm!(config_path) end,
          restart_reason_fun: fn _src -> "Extension declarations changed; restart Minga" end
        )

      assert {:error, result, _msg} = outcome
      assert result.apply_outcome == :rejected
      refute result.can_open_home?
    end

    test "untaken conditional set :agent_model after managed block keeps wizard-owned Apple default unlocked" do
      dir = tmp_dir()
      minga_dir = Path.join(dir, "minga")
      File.mkdir_p!(minga_dir)
      config_path = Path.join(minga_dir, "config.exs")
      gui_path = Path.join(minga_dir, "gui_settings.exs")

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:agent_model, "apple:system")
      # END minga onboarding

      if false do
        set :agent_model, "openai:gpt-4.1"
      end
      """)

      {:ok, opts} = start_supervised({Minga.Config.Options, name: nil})
      {:ok, keymap} = start_supervised({Minga.Keymap.Active, name: nil})

      loader =
        start_supervised!(
          {Minga.Config.Loader,
           name: nil, config_home: dir, options_server: opts, keymap_server: keymap}
        )

      initial = step3_state()
      st = %{initial | interaction: %{initial.interaction | options_server: opts}}

      assert Minga.Config.Loader.agent_model_source(loader) == :config_managed

      opened =
        open_step3(st,
          platform: :macos,
          config_path: config_path,
          gui_settings_path: gui_path,
          loader_server: loader
        )
        |> OnboardingCommands.start_apple_probe(apple_probe_fun: fn -> {:ok, 4096} end)

      assert_receive {:onboarding_apple_probe, ref, {:ok, 4096}}
      opened = OnboardingCommands.handle_apple_probe(opened, ref, {:ok, 4096})

      assert current_onboarding(opened).apple_selected?
      assert current_onboarding(opened).apple_source_label == ""
      assert Onboarding.apple_can_toggle?(current_onboarding(opened))
    end

    test "overlapping FinishRunner saves serialize so a failed credential claim rolls back cleanly" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      {:ok, gw1} = ModelGateway.new("first", base_url: "https://first.example/v1")
      {:ok, gw2} = ModelGateway.new("second", base_url: "https://second.example/v1")
      parent = self()

      t1 =
        Task.async(fn ->
          FinishRunner.run(
            %{
              config_path: config_path,
              gui_settings_path: gui_path,
              changes: %{options: %{font_size: 16}, new_gateway: gw1},
              overlay_keys: [:font_size],
              gateway_commit: %{gateway: gw1, token: Secret.new("t1"), discovered_ids: ["m1"]}
            },
            writer_server: writer,
            loader_server: nil,
            route_registry: nil,
            credential_opts: [config_dir: dir],
            claim_gateway_fun: fn _sec, _gw, _ids, _opts ->
              send(parent, :first_claiming)

              receive do
                :fail_first -> {:error, :eacces}
              end
            end
          )
        end)

      assert_receive :first_claiming

      t2 =
        Task.async(fn ->
          FinishRunner.run(
            %{
              config_path: config_path,
              gui_settings_path: gui_path,
              changes: %{options: %{font_size: 18}, new_gateway: gw2},
              overlay_keys: [:font_size],
              gateway_commit: %{gateway: gw2, token: Secret.new("t2"), discovered_ids: ["m2"]}
            },
            writer_server: writer,
            loader_server: nil,
            route_registry: nil,
            credential_opts: [config_dir: dir],
            claim_gateway_fun: fn _sec, _gw, _ids, _opts -> {:ok, "conn-2"} end
          )
        end)

      send(t1.pid, :fail_first)
      assert {:error, first_res, _msg} = Task.await(t1)
      assert first_res.apply_outcome == :pending
      assert {:ok, second_res} = Task.await(t2)
      assert second_res.apply_outcome == :applied

      final_config = File.read!(config_path)
      refute final_config =~ ":first"
      assert final_config =~ ":second"
    end

    test "OAuthOwner.fail preserves specific sanitized failure cause in authoritative outcome" do
      {:ok, owner} =
        OAuthOwner.start_link(
          oauth_path: Path.join(tmp_dir(), "oauth.json"),
          editor_pid: self()
        )

      {:ok, ref} = OAuthOwner.begin(owner, self())
      assert :ok = OAuthOwner.fail(owner, ref, :browser_launch_failed)
      assert_receive {:onboarding_oauth_outcome, ^ref, {:error, :browser_launch_failed}}
    end

    test "FinishRunner returns a clean retryable permission error when parent directory is read-only" do
      dir = tmp_dir()
      readonly_dir = Path.join(dir, "readonly")
      File.mkdir_p!(readonly_dir)
      on_exit(fn -> File.chmod(readonly_dir, 0o755) end)
      File.chmod!(readonly_dir, 0o555)

      config_path = Path.join(readonly_dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      assert {:error, result, message} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{font_size: 16}},
                   overlay_keys: [:font_size],
                   gateway_commit: nil
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: [config_dir: dir]
               )

      assert result.phase == :failed
      assert result.apply_outcome == :pending
      assert result.can_retry?
      refute result.can_open_home?
      refute result.can_continue_to_home?
      assert is_binary(message) and message != ""
      assert message =~ "config.exs"
      assert String.downcase(message) =~ "writable" or String.downcase(message) =~ "permission"
    end
  end

  defp save_font_through_loader(origin, mode) do
    dir = tmp_dir()
    config_root = Path.join(dir, "minga")
    File.mkdir_p!(config_root)
    config_path = Path.join(config_root, "config.exs")
    gui_path = Path.join(config_root, "gui_settings.exs")
    File.write!(config_path, "use Minga.Config\nset :font_size, 22\n")

    opts =
      start_supervised!({Options, name: nil, events_registry: __MODULE__.AppearanceEvents},
        id: {Options, mode}
      )

    keymap = start_supervised!({Minga.Keymap.Active, name: nil}, id: {Minga.Keymap.Active, mode})
    writer = start_supervised!({Writer, name: nil, path: gui_path}, id: {Writer, mode})

    loader =
      start_supervised!(
        {Minga.Config.Loader,
         name: nil, config_home: dir, options_server: opts, keymap_server: keymap},
        id: {Minga.Config.Loader, mode}
      )

    assert Options.get(opts, :font_size) == 22

    if mode == :partially_applied,
      do: File.write!(Path.join(config_root, "after.exs"), "raise \"boom in after.exs\"\n")

    initial = step3_state(nil)
    state = %{initial | interaction: %{initial.interaction | options_server: opts}}

    saved =
      state
      |> open_step3(
        origin: origin,
        config_path: config_path,
        gui_settings_path: gui_path,
        loader_server: loader
      )
      |> OnboardingCommands.set_font_size(18)
      |> OnboardingCommands.finish(writer_server: writer, loader_server: loader, async?: false)

    assert current_onboarding(saved).finish.apply_outcome == mode
    assert Options.get(opts, :font_size) == 18
    {saved, opts, config_path}
  end

  defp open_step3(st, opts \\ []) do
    dir = tmp_dir()

    OnboardingCommands.open(
      st,
      Keyword.merge(
        [
          origin: :setup,
          steps: [:keys, :appearance, :ai],
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs"),
          route_registry: nil,
          credential_opts: [config_dir: dir],
          oauth_path: Path.join(dir, "oauth.json"),
          probe_async?: false
        ],
        opts
      )
    )
  end

  defp put_onboarding(st, %Onboarding{} = onb) do
    MingaEditor.Shell.Traditional.ModalWorkflow.transition(st, {:onboarding, onb})
  end

  defp current_onboarding(%{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
       }),
       do: onb

  defp current_onboarding(_state), do: nil

  defp build_onboarding_model(st) do
    input = MingaEditor.RenderPipeline.Input.from_editor_state(st)

    ctx = %MingaEditor.Frontend.Emit.Context{
      intent: input.intent,
      workspace: input.workspace,
      windows: input.windows,
      layout: input.layout,
      font_registry: input.font_registry,
      title: "Minga"
    }

    MingaEditor.RenderModel.UI.OnboardingBuilder.build(ctx)
  end

  defp tmp_dir do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-onboarding-step3-#{suffix}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
