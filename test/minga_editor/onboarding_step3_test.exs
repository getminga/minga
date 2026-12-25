defmodule MingaEditor.OnboardingStep3Test do
  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Protocol.Opcodes
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.Onboarding.FinishRunner
  alias MingaEditor.Onboarding.OAuthOwner
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding

  describe "per-platform step gating (AC 1)" do
    test "keeps :macos and :gtk4 on [:keys, :appearance] until native Step 3 UIs opt in" do
      assert Onboarding.enabled_steps(:macos) == [:keys, :appearance]
      assert Onboarding.enabled_steps(:gtk4) == [:keys, :appearance]

      ctx = start_editor("")
      st = open_step3(state(ctx))
      onb = current_onboarding(st)
      assert onb.steps == [:keys, :appearance, :ai]
    end
  end

  describe "Apple Intelligence default-model choice (AC 4)" do
    test "drafts apple:system when eligible, restores prior hosted default on toggle off, and omits row on Linux" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :agent_model, "anthropic:claude-sonnet-4")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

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
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil)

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
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil)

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
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :agent_model, "openai:gpt-5")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        Path.join(dir, "after.exs"),
        ~s|use Minga.Config\nset :agent_model, "apple:system"\n|
      )

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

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
      ctx = start_editor("")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        Path.join(dir, "after.exs"),
        ~s|use Minga.Config\nset :agent_model, "anthropic:claude-sonnet-4"\n|
      )

      st =
        open_step3(state(ctx),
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
      ctx = start_editor("")
      st = open_step3(state(ctx), platform: :macos)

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
      ctx = start_editor("")
      st = open_step3(state(ctx), credential_opts: cred_opts)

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
      reopened = open_step3(state(ctx), credential_opts: cred_opts)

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
      ctx = start_editor("")
      st = open_step3(state(ctx), oauth_path: oauth_path, oauth_owner: owner)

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
      ctx = start_editor("")

      # Spawn without injecting oauth_owner so Commands.Onboarding owns and tears down OAuthOwner.
      st = open_step3(state(ctx), oauth_path: oauth_path)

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

      ctx = start_editor("")

      st =
        open_step3(state(ctx),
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
                   gateway_commit: %{gateway: new_gw, token: "acme-token", discovered_ids: ["g1"]}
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

      # Direction 2: credential already exists (created after verify) rejects and rolls back config & overlay.
      :ok = Credentials.store_gateway(new_gw, "raced-token", ["r1"], cred_opts)

      assert {:error, result2, _msg2} =
               FinishRunner.run(
                 %{
                   config_path: config_path,
                   gui_settings_path: gui_path,
                   changes: %{options: %{theme: :catppuccin_latte}, new_gateway: new_gw},
                   overlay_keys: [:theme],
                   gateway_commit: %{gateway: new_gw, token: "acme-token", discovered_ids: ["g1"]}
                 },
                 writer_server: writer,
                 loader_server: nil,
                 route_registry: nil,
                 credential_opts: cred_opts
               )

      assert result2.phase == :failed
      assert result2.apply_outcome == :pending
      assert File.read!(config_path) == original_config
      assert File.read!(gui_path) =~ ":astrodark"
      {:ok, raced_cred} = Credentials.route_credential("gateway-acme", cred_opts)
      assert {:ok, "raced-token"} = ModelGateway.bound_token(new_gw, raced_cred)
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
                   gateway_commit: %{gateway: gw, token: "tok", discovered_ids: ["m1"]}
                 },
                 writer_server: writer,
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
                   gateway_commit: %{gateway: gw2, token: "tok2", discovered_ids: ["m2"]},
                   changed_extensions: [:claude_bridge]
                 },
                 writer_server: writer,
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
      ctx = start_editor("")
      st = open_step3(state(ctx))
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
      ctx = start_editor("")

      st =
        open_step3(state(ctx),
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
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "temporary lock"} end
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
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:rejected, "still locked"} end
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
          route_registry: registry,
          credential_opts: cred_opts,
          restart_reason_fun: fn _src -> nil end,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end
        )

      assert current_onboarding(st_ok).finish.phase == :completed
      assert current_onboarding(st_ok).finish.apply_outcome == :applied
      assert current_onboarding(st_ok).finish.can_open_home?
    end

    test "verified_gateway_struct/1 uses cached gateway_existing_names without hitting global registry" do
      ctx = start_editor("")
      st = open_step3(state(ctx))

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

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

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
          oauth_path: Path.join(dir, "oauth.json")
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

  defp tmp_dir do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-onboarding-step3-#{suffix}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
