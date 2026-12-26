defmodule MingaEditor.OnboardingStep5Test do
  use Minga.Test.EditorCase, async: false

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Test.TempDir
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Onboarding.Extras

  describe "per-platform step gating and managed-block preservation (AC 1)" do
    test "enables :extras on both :macos and :gtk4" do
      assert Onboarding.enabled_steps(:macos) == [:keys, :appearance, :ai, :integrations, :extras]
      assert Onboarding.enabled_steps(:gtk4) == [:keys, :appearance, :ai, :integrations, :extras]

      ctx = start_editor("")
      st = open_step5(state(ctx))
      assert current_onboarding(st).steps == [:keys, :appearance, :ai, :integrations, :extras]
    end

    test "reopening :setup for a font-only edit preserves model_gateway, extensions + Hex/Git sources, MCP, and safety policies" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :vim)
      Elixir.Minga.Config.set(:font_size, 13)
      Elixir.Minga.Config.set(:mcp_server, :sessions)
      Elixir.Minga.Config.set(:agent_tool_approval, :all)
      Elixir.Minga.Config.set(:agent_sandbox_enabled, true)
      Elixir.Minga.Config.extension(:claude_bridge, hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.1")
      Elixir.Minga.Config.extension(:minga_org, git: "https://github.com/getminga/minga-org")
      Elixir.Minga.Config.model_gateway(:acme, base_url: "https://gw.acme.example/v1")
      # END minga onboarding
      """)

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      onb = current_onboarding(st)
      assert onb.extras.approval_mode == :all_preserved
      refute onb.extras.approval_touched?
      assert onb.extras.sandbox_enabled?
      refute onb.extras.sandbox_touched?
      refute onb.extras.extension_source_touched?

      st =
        st
        |> OnboardingCommands.set_font_size(16)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :sessions end
        )

      saved = File.read!(config_path)
      assert saved =~ "Elixir.Minga.Config.set(:font_size, 16)"
      assert saved =~ "Elixir.Minga.Config.set(:mcp_server, :sessions)"
      assert saved =~ "Elixir.Minga.Config.set(:agent_tool_approval, :all)"
      assert saved =~ "Elixir.Minga.Config.set(:agent_sandbox_enabled, true)"
      assert saved =~ ~s(hex: "minga_claude_bridge")
      assert saved =~ ~s(git: "https://github.com/getminga/minga-org")
      assert saved =~ "model_gateway(:acme"
      assert current_onboarding(st).finish.phase == :completed
    end

    test "projects pending ON FINISH tasks before Finish starts for MCP, SSH, and removing the last installed extension" do
      ctx = start_editor("")
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.extension(:minga_git_extended, git: "https://github.com/getminga/minga-git-extended")
      # END minga onboarding
      """)

      st =
        open_step5(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.remote_host_change("dev@box.tailnet")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.select_step(:extras)

      model_with_integrations = OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4)
      assert model_with_integrations.finish.phase == :idle

      ids_with_integrations = Enum.map(model_with_integrations.extras.finish_tasks, & &1.id)
      assert "save_config" in ids_with_integrations
      assert "apply_config" in ids_with_integrations
      assert "mcp_harnesses" in ids_with_integrations
      assert "ssh_bootstrap" in ids_with_integrations
      refute "extensions" in ids_with_integrations

      assert Enum.all?(
               model_with_integrations.extras.finish_tasks,
               &(&1.status == :pending)
             )

      # Deselecting the last installed extension still projects Save extensions.
      st_removed = OnboardingCommands.toggle_extension(st, "git_extended")
      model_removed = OnboardingBuilder.build_model(current_onboarding(st_removed), nil, :gtk4)
      ids_removed = Enum.map(model_removed.extras.finish_tasks, & &1.id)
      assert "extensions" in ids_removed

      assert Enum.find(model_removed.extras.finish_tasks, &(&1.id == "extensions")).status ==
               :pending
    end
  end

  describe "ADR-0003 extension changes, source switching, gateway commit, and sole-provider notice (AC 2)" do
    test "extension-only save marks extensions Saved for next launch, clears gui_settings overlay, and sets sole-provider notice" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(gui_path, "use Minga.Config\nset :agent_sandbox_enabled, false\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}
      File.write!(config_path, "use Minga.Config\nset :font_size, 13\n")

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:extras)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> OnboardingCommands.set_extension_source(:hex)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> OnboardingCommands.toggle_extension("claude_bridge")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      saved = File.read!(config_path)
      assert saved =~ ~s(git: "https://github.com/getminga/minga-git-extended")
      assert saved =~ ~s(hex: "minga_claude_bridge")
      refute File.read!(gui_path) =~ ":agent_sandbox_enabled"

      onb = current_onboarding(st)
      assert onb.finish.phase == :completed
      assert onb.finish.apply_outcome == :saved_for_next_launch
      assert onb.finish.can_open_home?
      assert onb.finish.restart_summary =~ "Claude Code will be available after Minga restarts"

      save_task = find_task(onb, "save_config")
      assert save_task.label == "Save config.exs"
      refute save_task.label =~ "credentials.json"
      assert save_task.status == :done

      ext_task = find_task(onb, "extensions")
      assert ext_task.status == :saved_for_next_launch
      assert ext_task.detail == "Saved for next launch"
    end

    test "new gateway + extension save shows combined atomic gateway save row and preserves existing gateway on earlier restart" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.gateway_toggle(true)
        |> OnboardingCommands.gateway_update({:set_name, "corp"})
        |> OnboardingCommands.gateway_update({:set_base_url, "https://corp.example/v1"})
        |> OnboardingCommands.gateway_update({:set_token, "tok-secret-123"})
        |> OnboardingCommands.gateway_update(
          {:upsert_manual_model, "corp-fast", true, 128_000, 8192}
        )
        |> OnboardingCommands.gateway_verify(
          async?: false,
          verify_fun: fn _gw, _tok -> {:ok, ["corp-fast"]} end
        )

      assert_receive {:onboarding_gateway_verify_result, vref, vfp, vres}

      st =
        st
        |> OnboardingCommands.handle_gateway_verify_result(vref, vfp, vres)
        |> OnboardingCommands.toggle_extension("org_mode")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          claim_gateway_fun: fn _tok, gw, _ids, _opts ->
            send(test_pid, {:claimed_gw, gw.name})
            {:ok, "conn-corp-1"}
          end,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      assert_received {:claimed_gw, "corp"}
      onb = current_onboarding(st)
      assert find_task(onb, "save_config").label == "Save config.exs and gateway credential"
      assert find_task(onb, "save_config").status == :done
      assert find_task(onb, "extensions").status == :saved_for_next_launch
      assert onb.finish.apply_outcome == :saved_for_next_launch

      # Reopening with an existing gateway while restart is pending keeps the existing gateway intact.
      existing_cfg = File.read!(config_path)
      assert existing_cfg =~ "model_gateway(:corp"

      st2 =
        open_step5(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension restart required before config reload."
          end
        )

      assert File.read!(config_path) =~ "model_gateway(:corp"
      assert current_onboarding(st2).finish.apply_outcome == :saved_for_next_launch
      assert find_task(current_onboarding(st2), "save_config").label == "Save config.exs"
    end

    test "switching an existing extension source between Hex and Git marks Saved for next launch" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.extension(:claude_bridge, hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.1")
      # END minga onboarding
      """)

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_extension_source(:git)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      saved = File.read!(config_path)
      assert saved =~ ~s(git: "https://github.com/getminga/minga-claude-bridge")
      refute saved =~ ~s(hex: "minga_claude_bridge")
      onb = current_onboarding(st)
      assert onb.finish.apply_outcome == :saved_for_next_launch
      assert onb.finish.restart_summary =~ "switch the source for Claude Code"
      assert find_task(onb, "extensions").status == :saved_for_next_launch
    end

    test "MCP access reduction runs immediately alongside extension restart delay and all-failed harnesses do not claim settings written" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      live_mode = start_supervised!({Agent, fn -> :sessions end})

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:mcp_reduced, mode})
            Agent.update(live_mode, fn _ -> mode end)
            {:ok, mode}
          end,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      assert_received {:mcp_reduced, :read_only}
      assert current_onboarding(st).finish.apply_outcome == :saved_for_next_launch

      # Verify Step 4 restart_mode_summary fix: when every selected harness fails during a restart-pending Apply,
      # restart_summary must NOT claim harness settings were written.
      st2 =
        open_step5(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:sessions)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :off end,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          mcp_apply_fun: fn targets, _opts ->
            {:ok,
             %{
               "harnesses" =>
                 Enum.map(targets, fn id ->
                   %{"id" => id, "name" => id, "status" => "failed", "error" => "EACCES"}
                 end)
             }}
          end
        )

      refute current_onboarding(st2).finish.restart_summary =~ "Harness settings were written"
      assert current_onboarding(st2).finish.restart_summary =~ "Live MCP server remains off"
      assert find_task(current_onboarding(st2), "apply_config").status == :saved_for_next_launch
      assert find_task(current_onboarding(st2), "mcp_harnesses").status == :failed
    end

    test "successful Apply with failing MCP harness keeps apply_config non-failed and preserves sole-provider restart notice" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.toggle_extension("claude_bridge")
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :off end,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          mcp_apply_fun: fn targets, _opts ->
            {:ok,
             %{
               "harnesses" =>
                 Enum.map(targets, fn id ->
                   %{"id" => id, "name" => id, "status" => "failed", "error" => "EACCES"}
                 end)
             }}
          end
        )

      onb = current_onboarding(st)
      assert onb.finish.phase == :failed
      assert onb.finish.apply_outcome == :partially_applied
      assert onb.finish.can_retry?
      assert onb.finish.can_continue_to_home?
      assert find_task(onb, "save_config").status == :done
      assert find_task(onb, "apply_config").status == :saved_for_next_launch
      assert find_task(onb, "mcp_harnesses").status == :failed

      assert onb.finish.restart_summary =~
               "Claude Code will be available after Minga restarts and finishes installing."

      # Also confirm live :applied reload + failing MCP harness keeps apply_config :done.
      gui2_path = Path.join(dir, "gui2.exs")

      writer2 =
        start_supervised!(
          Supervisor.child_spec({Writer, name: nil, path: gui2_path}, id: :writer2)
        )

      st_live =
        open_step5(state(ctx),
          origin: :first_run,
          config_path: Path.join(dir, "config2.exs"),
          gui_settings_path: gui2_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer2,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          mcp_apply_fun: fn targets, _opts ->
            {:ok,
             %{
               "harnesses" =>
                 Enum.map(targets, fn id ->
                   %{"id" => id, "name" => id, "status" => "failed", "error" => "EACCES"}
                 end)
             }}
          end
        )

      assert find_task(current_onboarding(st_live), "apply_config").status == :done
      assert find_task(current_onboarding(st_live), "mcp_harnesses").status == :failed
    end

    test "rebuilds frozen_plan from edited draft when retrying after a pre-Save failure" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :font_size, 13\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st_fail =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:extras)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          after_credential_hook: fn -> {:error, :simulated_save_failure} end
        )

      onb_fail = current_onboarding(st_fail)
      refute onb_fail.config_saved?
      assert find_task(onb_fail, "cli_launcher") == nil
      assert find_task(onb_fail, "extensions") == nil

      # Edit Step 5 choices before retrying the failed Save.
      st_retried =
        st_fail
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.toggle_extension("org_mode")
        |> OnboardingCommands.retry_failed(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :rebuilt_cli_installed)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/Applications/Minga.app/minga"}}
          end
        )

      assert_received :rebuilt_cli_installed
      onb_retried = current_onboarding(st_retried)
      assert onb_retried.finish.phase == :completed
      assert find_task(onb_retried, "cli_launcher").status == :done
      assert find_task(onb_retried, "extensions").status == :saved_for_next_launch
      assert File.read!(config_path) =~ ~s(git: "https://github.com/getminga/minga-org")
    end
  end

  describe "truthful Step 5 defaults: :all approval, async sandbox probe, package-managed CLI (AC 3)" do
    test "preserves :agent_tool_approval = :all as :all_preserved until explicitly changed" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :agent_tool_approval, :all)
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      onb = current_onboarding(st)
      assert onb.extras.approval_mode == :all_preserved
      refute Map.has_key?(Onboarding.draft_options(onb), :agent_tool_approval)

      st = OnboardingCommands.set_agent_approval(st, :destructive)
      assert current_onboarding(st).extras.approval_mode == :destructive
      assert Onboarding.draft_options(current_onboarding(st)).agent_tool_approval == :destructive
    end

    test "async sandbox probe surfaces unavailable unconfined-with-warning vs fail-closed and tooltip" do
      ctx = start_editor("")
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        open_step5(state(ctx),
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.start_sandbox_probe(
          sandbox_probe_fun: fn [] ->
            {:error, :backend_unavailable, "bwrap not installed"}
          end,
          sandbox_fail_if_unavailable_fun: fn -> false end
        )

      assert_receive {:onboarding_sandbox_probe, ref1, res1, false}
      st = OnboardingCommands.handle_sandbox_probe(st, ref1, res1, false)
      model1 = OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4)
      refute model1.extras.sandbox_available?
      assert model1.extras.sandbox_status_note =~ "unconfined with a warning"
      assert model1.extras.sandbox_tooltip =~ "Seatbelt"
      assert model1.extras.sandbox_tooltip =~ "Bubblewrap"

      st =
        OnboardingCommands.start_sandbox_probe(st,
          sandbox_probe_fun: fn [] ->
            {:error, :backend_unavailable, "bwrap not installed"}
          end,
          sandbox_fail_if_unavailable_fun: fn -> true end
        )

      assert_receive {:onboarding_sandbox_probe, ref2, res2, true}
      st = OnboardingCommands.handle_sandbox_probe(st, ref2, res2, true)
      onb2 = current_onboarding(st)
      assert onb2.extras.sandbox_status_note =~ "fail-closed"
    end

    test "async CLI installer probe marks package-managed launcher already installed and ignores install toggle" do
      ctx = start_editor("")
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        open_step5(state(ctx),
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.start_cli_installer_probe(
          cli_inspect_fun: fn _opts ->
            {:already_installed, "/usr/bin/minga", :package_manager}
          end
        )

      assert_receive {:onboarding_cli_installer_probe, ref, status, iopts}
      st = OnboardingCommands.handle_cli_installer_probe(st, ref, status, iopts)
      st = OnboardingCommands.set_install_cli(st, true)

      onb = current_onboarding(st)
      assert onb.extras.cli_already_installed?
      refute onb.extras.install_cli?
      assert onb.extras.cli_status_note =~ "package manager"

      idle_tasks =
        onb
        |> MingaEditor.State.Onboarding.finish_plan_info()
        |> MingaEditor.State.Onboarding.Extras.preview_tasks()

      refute Enum.any?(idle_tasks, &(&1.id == "cli_launcher"))
    end
  end

  describe "frozen ON FINISH checklist, locking, dependency blocking, and Retry failed (AC 4 & 5)" do
    test "locks edits and navigation while running, keeps editable on pre-Save failure, and locks Step 5 edits after Save" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}
      File.write!(config_path, "use Minga.Config\nset :font_size, 13\n")

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:extras)

      # Pre-Save failure via unwritable overlay / hook rollback leaves form editable and dependents :blocked.
      st_fail =
        st
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          after_credential_hook: fn -> {:error, :overlay_write_failed} end
        )

      onb_fail = current_onboarding(st_fail)
      refute onb_fail.config_saved?
      assert onb_fail.finish.phase == :failed
      assert onb_fail.finish.can_retry?
      refute onb_fail.finish.can_open_home?
      refute onb_fail.finish.can_continue_to_home?
      assert find_task(onb_fail, "save_config").status == :failed
      assert find_task(onb_fail, "apply_config").status == :blocked
      assert find_task(onb_fail, "extensions").status == :blocked
      assert find_task(onb_fail, "cli_launcher").status == :blocked

      # Still editable after pre-Save failure.
      st_fail = OnboardingCommands.set_agent_approval(st_fail, :destructive)
      assert current_onboarding(st_fail).extras.approval_mode == :destructive

      # While Finish runs, edits, stepper, Back, Skip, and Esc are locked.
      running_onb = Onboarding.set_finish_running(current_onboarding(st_fail), make_ref())
      st_running = modal_workflow_put(st_fail, running_onb)

      assert current_onboarding(OnboardingCommands.set_sandbox_enabled(st_running, true)).extras.sandbox_enabled? ==
               false

      assert current_onboarding(OnboardingCommands.select_step(st_running, :keys)).active_step ==
               :extras

      assert current_onboarding(OnboardingCommands.back(st_running)).active_step == :extras
      assert {:handled, ^st_running} = OnboardingInput.handle_key(st_running, 27, 0)

      # After Save succeeds with optional CLI failure, Step 5 edits are locked, Continue to Home works,
      # and Retry failed re-runs ONLY the CLI installer (preserving save_config and apply_config :done).
      st_partial =
        OnboardingCommands.retry_failed(st_fail,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_install_attempt_1)
            {:error, {:permission_denied, "/usr/local/bin/minga", :eacces}}
          end,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      assert_received :cli_install_attempt_1
      onb_partial = current_onboarding(st_partial)
      assert onb_partial.config_saved?
      assert onb_partial.finish.phase == :failed
      assert onb_partial.finish.can_retry?
      assert onb_partial.finish.can_continue_to_home?
      refute onb_partial.finish.can_open_home?
      assert find_task(onb_partial, "save_config").status == :done
      assert find_task(onb_partial, "apply_config").status == :saved_for_next_launch
      assert find_task(onb_partial, "extensions").status == :saved_for_next_launch
      assert find_task(onb_partial, "cli_launcher").status == :failed
      assert onb_partial.finish.recovery_text =~ "Permission denied"
      assert onb_partial.finish.recovery_text =~ "Choose Retry failed or continue to Home."

      # Post-Save edit lock holds.
      st_locked = OnboardingCommands.set_agent_approval(st_partial, :none)
      assert current_onboarding(st_locked).extras.approval_mode == :destructive

      st_recovered =
        OnboardingCommands.retry_failed(st_partial,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn ->
            send(test_pid, :unexpected_reload)
            {:evaluated, :ok, nil, nil}
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_install_attempt_2)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/Applications/Minga.app/minga"}}
          end
        )

      assert_received :cli_install_attempt_2
      refute_received :unexpected_reload
      onb_rec = current_onboarding(st_recovered)
      assert onb_rec.finish.phase == :completed
      assert onb_rec.finish.apply_outcome == :saved_for_next_launch
      assert onb_rec.finish.can_open_home?
      refute onb_rec.finish.can_retry?
      assert find_task(onb_rec, "cli_launcher").status == :done
    end

    test "partial Apply re-runs loader, keeps dependent tasks :blocked, and preserves succeeded CLI link on Retry failed" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, {:error, "boom"}, nil, nil} end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_ran)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/app/minga"}}
          end
        )

      assert_received :cli_ran
      onb = current_onboarding(st)
      assert onb.loader_applied?
      assert find_task(onb, "save_config").status == :done
      assert find_task(onb, "apply_config").status == :failed
      assert find_task(onb, "extensions").status == :blocked
      assert find_task(onb, "cli_launcher").status == :done
      assert onb.finish.can_retry?
      assert onb.finish.can_continue_to_home?

      # Retry while Apply still fails: reload_fun MUST run again despite loader_applied?,
      # dependent tasks stay :blocked, and already-succeeded CLI link is not re-run.
      st2 =
        OnboardingCommands.retry_failed(st,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn ->
            send(test_pid, :reload_attempt_2)
            {:evaluated, {:error, "still broken"}, nil, nil}
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_ran_twice)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/app/minga"}}
          end
        )

      assert_received :reload_attempt_2
      refute_received :cli_ran_twice
      onb2 = current_onboarding(st2)
      assert find_task(onb2, "apply_config").status == :failed
      assert find_task(onb2, "extensions").status == :blocked
      assert find_task(onb2, "cli_launcher").status == :done
      assert onb2.finish.can_retry?

      # Retry succeeds on Apply: loader runs again, dependent extension row unblocks, CLI is preserved.
      st3 =
        OnboardingCommands.retry_failed(st2,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn ->
            send(test_pid, :reload_attempt_3)
            {:evaluated, :ok, nil, nil}
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_ran_twice)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/app/minga"}}
          end
        )

      assert_received :reload_attempt_3
      refute_received :cli_ran_twice
      onb3 = current_onboarding(st3)
      assert onb3.finish.phase == :completed
      assert onb3.finish.status_text == "Setup saved"
      assert onb3.finish.can_open_home?
      assert find_task(onb3, "apply_config").status == :done
      assert find_task(onb3, "extensions").status == :saved_for_next_launch
      assert find_task(onb3, "cli_launcher").status == :done
    end

    test "partial MCP harness failure preserves already-dispatched SSH bootstrap (:background) on Retry" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("antigravity")
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.remote_host_change("dev@box")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          bootstrap_fun: fn host_id, _opts ->
            send(test_pid, {:bootstrapped, host_id})
            {:ok, %{node: :minga@box}}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:mcp_targets_1, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "antigravity", "name" => "Antigravity", "status" => "configured"},
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "failed",
                   "error" => "EACCES"
                 }
               ]
             }}
          end
        )

      assert_receive {:bootstrapped, "dev@box"}
      assert_received {:mcp_targets_1, ["antigravity", "cursor"]}
      onb = current_onboarding(st)
      assert find_task(onb, "mcp_harnesses").status == :failed
      assert find_task(onb, "ssh_bootstrap").status == :background

      st2 =
        OnboardingCommands.retry_failed(st,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          bootstrap_fun: fn host_id, _opts ->
            send(test_pid, {:bootstrapped_twice, host_id})
            {:ok, %{node: :minga@box}}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:mcp_targets_2, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "cursor", "name" => "Cursor", "status" => "configured"}
               ]
             }}
          end
        )

      assert_received {:mcp_targets_2, ["cursor"]}
      refute_received {:bootstrapped_twice, _}
      onb2 = current_onboarding(st2)
      assert onb2.finish.phase == :completed
      assert onb2.finish.can_open_home?
      assert find_task(onb2, "mcp_harnesses").status == :done
      assert find_task(onb2, "ssh_bootstrap").status == :background
    end

    test "reports after.exs overrides for :agent_tool_approval and :agent_sandbox_enabled instead of claiming Applied live" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: opts,
          async?: false,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          effective_safety_fun: fn ->
            %{agent_tool_approval: :none, agent_sandbox_enabled: false}
          end
        )

      onb = current_onboarding(st)
      apply_task = find_task(onb, "apply_config")
      assert apply_task.status == :done
      refute apply_task.detail == "Applied live"
      assert apply_task.detail =~ "agent_tool_approval"
      assert apply_task.detail =~ "agent_sandbox_enabled"
      assert onb.finish.status_text =~ "override"
      assert onb.finish.recovery_text =~ "agent_tool_approval"
      assert onb.finish.recovery_text =~ "agent_sandbox_enabled"
    end

    test "preserves apply_config override detail and FinishResult warning when retrying a failed CLI install" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: opts,
          async?: false,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          effective_safety_fun: fn ->
            %{agent_tool_approval: :none, agent_sandbox_enabled: false}
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_install_attempt_1)
            {:error, {:permission_denied, "/usr/local/bin/minga", :eacces}}
          end
        )

      assert_received :cli_install_attempt_1
      onb = current_onboarding(st)
      apply_task = find_task(onb, "apply_config")
      assert apply_task.status == :done
      assert apply_task.detail =~ "Applied with config override:"
      assert apply_task.detail =~ "agent_tool_approval"
      assert apply_task.detail =~ "agent_sandbox_enabled"
      assert find_task(onb, "cli_launcher").status == :failed
      assert onb.finish.recovery_text =~ "agent_tool_approval"
      assert onb.finish.recovery_text =~ "agent_sandbox_enabled"
      assert onb.finish.recovery_text =~ "Permission denied"
      assert onb.finish.recovery_text =~ "Choose Retry failed or continue to Home."

      st2 =
        OnboardingCommands.retry_failed(st,
          writer_server: writer,
          loader_server: opts,
          async?: false,
          reload_fun: fn ->
            flunk("reload_fun must not run again when only retrying a failed CLI install")
          end,
          cli_install_fun: fn _opts ->
            send(test_pid, :cli_install_attempt_2)
            {:ok, {:installed, "/home/dev/.local/bin/minga", "/app/minga"}}
          end
        )

      assert_received :cli_install_attempt_2
      onb2 = current_onboarding(st2)
      apply_task2 = find_task(onb2, "apply_config")
      assert apply_task2.status == :done
      refute apply_task2.detail == "Applied live"
      assert apply_task2.detail =~ "Applied with config override:"
      assert apply_task2.detail =~ "agent_tool_approval"
      assert apply_task2.detail =~ "agent_sandbox_enabled"
      assert find_task(onb2, "cli_launcher").status == :done
      assert onb2.finish.phase == :completed
      assert onb2.finish.status_text =~ "override"
      assert onb2.finish.recovery_text =~ "agent_tool_approval"
      assert onb2.finish.recovery_text =~ "agent_sandbox_enabled"
    end

    test "advances save_config to :done, apply_config to :running, and keeps downstream rows :blocked at the Save milestone" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.toggle_extension("git_extended")

      {onb_frozen, _plan} =
        MingaEditor.Commands.Onboarding.Extras.freeze_for_finish(current_onboarding(st))

      ref = make_ref()
      st_running = modal_workflow_put(st, Onboarding.set_finish_running(onb_frozen, ref))

      saved_snapshot = %{
        config_path: config_path,
        digest: nil,
        options: %{},
        clear_options: [],
        changed_extensions: [:minga_git_extended],
        added_extensions: [:minga_git_extended],
        removed_extensions: [],
        switched_extensions: [],
        gateway_saved?: false
      }

      st_saved =
        OnboardingCommands.handle_finish_saved(st_running, ref, "digest-123", saved_snapshot)

      onb_saved = current_onboarding(st_saved)
      assert find_task(onb_saved, "save_config").status == :done
      assert find_task(onb_saved, "apply_config").status == :running
      assert find_task(onb_saved, "extensions").status == :blocked
      assert find_task(onb_saved, "cli_launcher").status == :blocked
      assert writer != nil
    end

    test "does not repeat a successful Apply when retrying a failed MCP harness" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("antigravity")
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          reload_fun: fn ->
            send(test_pid, :apply_ran_first)
            {:evaluated, :ok, nil, nil}
          end,
          mcp_apply_fun: fn _targets, _opts ->
            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "antigravity", "name" => "Antigravity", "status" => "configured"},
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "failed",
                   "error" => "EACCES"
                 }
               ]
             }}
          end
        )

      assert_received :apply_ran_first
      onb = current_onboarding(st)
      assert find_task(onb, "apply_config").status == :done
      assert find_task(onb, "mcp_harnesses").status == :failed

      st2 =
        OnboardingCommands.retry_failed(st,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          reload_fun: fn ->
            flunk("reload_fun must not be called again after Apply already succeeded")
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:retried_mcp_targets, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "cursor", "name" => "Cursor", "status" => "configured"}
               ]
             }}
          end
        )

      assert_received {:retried_mcp_targets, ["cursor"]}
      onb2 = current_onboarding(st2)
      assert onb2.finish.phase == :completed
      assert find_task(onb2, "apply_config").status == :done
      assert find_task(onb2, "mcp_harnesses").status == :done
    end

    test "dispatches all 5 Step 5 outbound surface actions through surface 194" do
      ctx = start_editor("")
      dir = TempDir.create!()

      st =
        open_step5(state(ctx),
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui.exs")
        )

      st =
        st
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_install_cli", 1})
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_agent_approval", 1})
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_sandbox_enabled", 1})
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_extension_source", 1})
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_extension", 0, 0, "git_extended"}
        )

      onb = current_onboarding(st)
      assert onb.extras.install_cli?
      assert onb.extras.approval_mode == :destructive
      assert onb.extras.sandbox_enabled?
      assert onb.extras.extension_source == :git
      assert MapSet.member?(onb.selected_plugins, :minga_git_extended)
    end
  end

  describe "end-to-end Home first-prompt journey and fresh-process restart persistence (AC 5)" do
    test "(e) finishes onboarding, opens *home*, and sends the first prompt through a stand-in provider" do
      test_pid = self()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      opts = start_supervised!({Options, name: nil})

      {:ok, _} = Options.set(opts, :agent_provider, :auto)
      {:ok, _} = Options.set(opts, :agent_model, "openai:gpt-native")

      resolver_opts = [
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
        models: [native_test_model("gpt-native", "GPT Native")],
        providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
      ]

      ctx =
        start_editor("",
          empty: true,
          project_root: dir,
          home: [place: :project, recents: [], git: nil],
          options_server: opts,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts: resolver_opts,
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn _model, messages, _opts ->
              send(test_pid, {:first_prompt_received, messages})
              stream_text_reply("Welcome to Home")
            end
          ]
        )

      st =
        open_step5(state(ctx),
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false
        )

      assert current_onboarding(st).finish.phase == :completed
      assert current_onboarding(st).finish.can_open_home?

      st = OnboardingCommands.open_home(st)
      assert st.shell_runtime.state.modal == :none
      :sys.replace_state(ctx.editor, fn _old -> st end)

      send(ctx.editor, {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}})
      await_gpt_native_picker(ctx.editor, 50)

      {:picker, %{picker_ui: pui}} = state(ctx).shell_runtime.state.modal

      {idx, _i, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT Native"
        end)

      send(
        ctx.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
      )

      send(
        ctx.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Hello from onboarding"}}}
      )

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:first_prompt_received, _messages}
      assert state(ctx).workspace.launchpad != nil
    end

    test "(f) saved config.exs with cleared gui_settings.exs persists across a fresh BEAM process" do
      dir = TempDir.create!()
      xdg_config = Path.join(dir, "xdg")
      minga_cfg_dir = Path.join(xdg_config, "minga")
      File.mkdir_p!(minga_cfg_dir)
      cfg_file = Path.join(minga_cfg_dir, "config.exs")
      gui_file = Path.join(minga_cfg_dir, "gui_settings.exs")

      File.write!(
        gui_file,
        "use Minga.Config\nset :theme, :catppuccin_latte\nset :agent_sandbox_enabled, false\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_file})
      opts = start_supervised!({Options, name: nil})
      ctx = start_editor("")
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step5(st,
          origin: :first_run,
          config_path: cfg_file,
          gui_settings_path: gui_file
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(15)
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end
        )

      assert current_onboarding(st).finish.apply_outcome == :saved_for_next_launch

      ebins =
        Path.wildcard(Path.join(File.cwd!(), "_build/test/lib/*/ebin"))
        |> Enum.flat_map(fn dir_path -> ["-pa", dir_path] end)

      script = """
      Application.put_env(:minga, :start_editor, false)
      Application.put_env(:minga, :backend, :headless)
      Application.put_env(:minga, :start_extension_installs, false)
      {:ok, _} = Minga.Config.Options.start_link([])
      {:ok, _} = Minga.Command.Registry.start_link([])
      {:ok, _} = Minga.Keymap.Active.start_link([])
      {:ok, _} = Minga.Keymap.Scope.Registry.start_link([])
      {:ok, _} = Minga.Tool.Recipe.Registry.start_link([])
      {:ok, _} = Minga.Extension.ContributionCleanup.start_link([])
      {:ok, _} = Minga.Config.ThemeRegistry.start_link([])
      :ok = Minga.Config.ThemeRegistry.register_themes(%{astrodark: :builtin_stub}, :builtin)
      {:ok, _} = Minga.Extension.ArtifactGenerationState.start_link([])
      {:ok, _} = Minga.Extension.ArtifactAdmission.start_link([])
      {:ok, _} = Minga.Extension.Registry.start_link([])
      {:ok, _} = Minga.Config.Loader.start_link([])
      result = %{
        editing_model: Minga.Config.Options.get(:editing_model),
        theme: Minga.Config.Options.get(:theme),
        font_size: Minga.Config.Options.get(:font_size),
        mcp_server: Minga.Config.Options.get(:mcp_server),
        agent_tool_approval: Minga.Config.Options.get(:agent_tool_approval),
        agent_sandbox_enabled: Minga.Config.Options.get(:agent_sandbox_enabled),
        has_git_extended: match?({:ok, _}, Minga.Extension.Registry.get(:minga_git_extended)),
        load_error: Minga.Config.Loader.load_error()
      }
      IO.puts("PERSIST:" <> inspect(result))
      """

      {output, exit_code} =
        System.cmd("elixir", ebins ++ ["-e", script],
          stderr_to_stdout: true,
          env: [{"XDG_CONFIG_HOME", xdg_config}]
        )

      assert exit_code == 0, "fresh process failed: #{output}"
      assert output =~ "editing_model: :cua"
      assert output =~ "theme: :astrodark"
      assert output =~ "font_size: 15"
      assert output =~ "mcp_server: :read_only"
      assert output =~ "agent_tool_approval: :destructive"
      assert output =~ "agent_sandbox_enabled: true"
      assert output =~ "has_git_extended: true"
      assert output =~ "load_error: nil"
      assert Loader.load_error() == nil
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp await_gpt_native_picker(editor, attempts) when attempts > 0 do
    if picker_has_gpt_native?(Minga.Test.Call.state(editor)) do
      :ok
    else
      receive do
      after
        20 -> await_gpt_native_picker(editor, attempts - 1)
      end
    end
  end

  defp await_gpt_native_picker(_editor, 0),
    do: flunk("timed out waiting for GPT Native in picker")

  defp picker_has_gpt_native?(%{
         shell_runtime: %{
           state: %{modal: {:picker, %{picker_ui: %{activation_offer: %{items: items}}}}}
         }
       }) do
    Enum.any?(items, fn {_id, _idx, item} -> item.label == "GPT Native" end)
  end

  defp picker_has_gpt_native?(_state), do: false

  defp open_step5(st, opts \\ []) do
    dir = TempDir.create!()

    defaults = [
      origin: :first_run,
      steps: [:keys, :appearance, :ai, :integrations, :extras],
      config_path: Path.join(dir, "config.exs"),
      gui_settings_path: Path.join(dir, "gui_settings.exs"),
      probe_async?: false
    ]

    OnboardingCommands.open(st, Keyword.merge(defaults, opts))
  end

  defp current_onboarding(%{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
       }),
       do: onb

  defp modal_workflow_put(st, %Onboarding{} = onb) do
    MingaEditor.Shell.Traditional.ModalWorkflow.transition(st, {:onboarding, onb})
  end

  defp find_task(%Onboarding{extras: %Extras{finish_tasks: tasks}}, id) do
    Enum.find(tasks, &(&1.id == id))
  end

  describe "idle ON FINISH task projection" do
    test "projects pending MCP harness, SSH bootstrap, and CLI rows on Step 5 before Finish runs" do
      ctx = start_editor("")

      st =
        open_step5(state(ctx))
        |> OnboardingCommands.select_step("extras")
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.remote_host_change("alice@devbox")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.set_install_cli(true)

      onb = current_onboarding(st)
      model = OnboardingBuilder.build_model(onb, nil, :macos)

      assert Enum.map(model.extras.finish_tasks, &{&1.id, &1.status}) == [
               {"save_config", :pending},
               {"apply_config", :pending},
               {"mcp_harnesses", :pending},
               {"ssh_bootstrap", :pending},
               {"cli_launcher", :pending}
             ]
    end

    test "includes pending extensions row when the last installed extension is deselected" do
      ctx = start_editor("")
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      extension(:minga_git_extended, git: "https://github.com/getminga/minga-git-extended")
      # END minga onboarding
      """)

      st =
        open_step5(state(ctx), config_path: config_path, gui_settings_path: gui_path)
        |> OnboardingCommands.select_step("extras")
        |> OnboardingCommands.toggle_extension("git_extended")

      onb = current_onboarding(st)
      assert Onboarding.removed_extensions(onb) == [:minga_git_extended]

      model = OnboardingBuilder.build_model(onb, nil, :macos)

      assert Enum.map(model.extras.finish_tasks, &{&1.id, &1.status}) == [
               {"save_config", :pending},
               {"apply_config", :pending},
               {"extensions", :pending}
             ]
    end
  end

  defp native_test_model(model_id, display_name) do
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
      extra: %{"reasoning_options" => []},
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
       model: %LLMDB.Model{provider: :openai, id: "gpt-native", model: "gpt-native"},
       context: ReqLLM.Context.new([])
     }}
  end
end
