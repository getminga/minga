defmodule MingaEditor.OnboardingStep5Test do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1]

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

  @events_registry __MODULE__.Events

  setup_all do
    start_supervised!({Minga.Events, name: @events_registry})
    :ok
  end

  describe "per-platform step gating and managed-block preservation (AC 1)" do
    test "enables :extras on both :macos and :gtk4" do
      assert Onboarding.enabled_steps(:macos) == [:keys, :appearance, :ai, :integrations, :extras]
      assert Onboarding.enabled_steps(:gtk4) == [:keys, :appearance, :ai, :integrations, :extras]

      st = open_step5(step5_state())
      assert current_onboarding(st).steps == [:keys, :appearance, :ai, :integrations, :extras]
    end

    test "reopening :setup for a font-only edit preserves model_gateway, extensions + Hex/Git sources, MCP, and safety policies" do
      opts = start_options()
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
      Elixir.Minga.Config.extension(:claude_bridge, hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.2.1")
      Elixir.Minga.Config.extension(:minga_org, git: "https://github.com/getminga/minga-org")
      Elixir.Minga.Config.model_gateway(:acme, base_url: "https://gw.acme.example/v1")
      # END minga onboarding
      """)

      st = step5_state(opts)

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
        |> finish(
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
        open_step5(step5_state(),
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(gui_path, "use Minga.Config\nset :agent_sandbox_enabled, false\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = step5_state(opts)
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
        |> finish(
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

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
          route_registry: nil,
          credential_opts: [config_dir: dir],
          verify_fun: fn _gw, _tok -> {:ok, ["corp-fast"]} end
        )

      assert_receive {:onboarding_gateway_verify_result, vref, vfp, vres}

      st =
        st
        |> OnboardingCommands.handle_gateway_verify_result(vref, vfp, vres)
        |> OnboardingCommands.toggle_extension("org_mode")
        |> finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          route_registry: nil,
          credential_opts: [config_dir: dir],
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
        open_step5(step5_state(),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> finish(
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.extension(:claude_bridge, hex: "minga_claude_bridge", app: :minga_claude_bridge, version: "~> 0.2.1")
      # END minga onboarding
      """)

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_extension_source(:git)
        |> finish(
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

      live_mode = start_supervised!({Agent, fn -> :sessions end})

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> finish(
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
        |> finish(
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.toggle_extension("claude_bridge")
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> finish(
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
        open_step5(step5_state(),
          origin: :first_run,
          config_path: Path.join(dir, "config2.exs"),
          gui_settings_path: gui2_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> finish(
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :font_size, 13\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

      st_fail =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:extras)
        |> finish(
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
        |> retry_failed(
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
      opts = start_options()
      {:ok, _} = Options.set(opts, :agent_tool_approval, :all)
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st = step5_state(opts)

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
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        open_step5(step5_state(),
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
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      st =
        open_step5(step5_state(),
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)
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
        |> finish(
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
        retry_failed(st_fail,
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
        retry_failed(st_partial,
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_install_cli(true)
        |> OnboardingCommands.toggle_extension("git_extended")
        |> finish(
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
        retry_failed(st,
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
        retry_failed(st2,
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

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
        |> finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          bootstrap_fun: fn "dev@box", _opts -> {:ok, %{node: :minga@box}} end,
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

      assert_receive {:onboarding_remote_bootstrap_result, "dev@box", {:ok, %{node: :minga@box}}}
      assert_received {:mcp_targets_1, ["antigravity", "cursor"]}
      onb = current_onboarding(st)
      assert find_task(onb, "mcp_harnesses").status == :failed
      assert find_task(onb, "ssh_bootstrap").status == :background

      retry =
        Task.async(fn ->
          receive do
            :retry ->
              retry_failed(st,
                writer_server: writer,
                loader_server: nil,
                async?: false,
                live_mcp_mode_fun: fn -> :read_only end,
                bootstrap_fun: fn "dev@box", _opts -> {:ok, %{node: :minga@box}} end,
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
          end
        end)

      st2 =
        with_child_spawn_trace(retry.pid, fn ->
          send(retry.pid, :retry)
          Task.await(retry, Minga.Test.Call.timeout())
        end)

      assert_received {:mcp_targets_2, ["cursor"]}
      onb2 = current_onboarding(st2)
      assert onb2.finish.phase == :completed
      assert onb2.finish.can_open_home?
      assert find_task(onb2, "mcp_harnesses").status == :done
      assert find_task(onb2, "ssh_bootstrap").status == :background
    end

    test "reports after.exs overrides for :agent_tool_approval and :agent_sandbox_enabled instead of claiming Applied live" do
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> finish(
          writer_server: writer,
          loader_server: nil,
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
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_agent_approval(:destructive)
        |> OnboardingCommands.set_sandbox_enabled(true)
        |> OnboardingCommands.set_install_cli(true)
        |> finish(
          writer_server: writer,
          loader_server: nil,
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
        retry_failed(st,
          writer_server: writer,
          loader_server: nil,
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
      config_path = Path.join(TempDir.create!(), "config.exs")

      st =
        open_step5(step5_state(), config_path: config_path)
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
    end

    test "does not repeat a successful Apply when retrying a failed MCP harness" do
      opts = start_options()
      dir = TempDir.create!()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = step5_state(opts)

      st =
        open_step5(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("antigravity")
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> finish(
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
        retry_failed(st,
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
      dir = TempDir.create!()

      st =
        open_step5(step5_state(),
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

  # ── Helpers ────────────────────────────────────────────────────────────────

  defp with_child_spawn_trace(pid, fun) do
    trace = :trace.session_create(__MODULE__, self(), [])

    try do
      assert 1 == :trace.process(trace, pid, true, [:procs])
      result = fun.()
      delivered = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}
      refute_received {:trace, ^pid, :spawn, _, _}
      result
    after
      :trace.session_destroy(trace)
    end
  end

  defp start_options do
    start_supervised!({Options, name: nil, events_registry: @events_registry}, id: make_ref())
  end

  defp finish(state, opts), do: OnboardingCommands.finish(state, local_finish_opts(opts))

  defp retry_failed(state, opts),
    do: OnboardingCommands.retry_failed(state, local_finish_opts(opts))

  defp local_finish_opts(opts) do
    Keyword.merge(
      [
        live_mcp_mode_fun: fn -> :off end,
        reconfigure_mcp_fun: fn mode -> flunk("unexpected MCP reconfiguration to #{mode}") end,
        stop_mcp_endpoint_fun: fn -> flunk("unexpected MCP endpoint stop") end
      ],
      opts
    )
  end

  defp step5_state(options \\ nil) do
    options = options || start_options()
    state = base_state(content: "", rendering: :disabled, port_manager: nil)
    put_in(state.interaction.options_server, options)
  end

  defp open_step5(st, opts \\ []) do
    config_path =
      Keyword.get_lazy(opts, :config_path, fn -> Path.join(TempDir.create!(), "config.exs") end)

    dir = Path.dirname(config_path)

    defaults = [
      origin: :first_run,
      steps: [:keys, :appearance, :ai, :integrations, :extras],
      config_path: config_path,
      gui_settings_path: Path.join(dir, "gui_settings.exs"),
      loader_server: nil,
      route_registry: nil,
      credential_opts: [config_dir: dir],
      oauth_path: Path.join(dir, "oauth.json"),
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
      st =
        open_step5(step5_state())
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
        open_step5(step5_state(), config_path: config_path, gui_settings_path: gui_path)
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
end
