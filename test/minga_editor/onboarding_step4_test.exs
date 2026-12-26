defmodule MingaEditor.OnboardingStep4Test do
  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding
  alias MingaEditor.State.Onboarding.Integrations

  describe "per-platform step gating and managed-block hydration (AC 1)" do
    test "enables :integrations on both :macos and :gtk4" do
      assert Onboarding.enabled_steps(:macos) == [:keys, :appearance, :ai, :integrations]
      assert Onboarding.enabled_steps(:gtk4) == [:keys, :appearance, :ai, :integrations]

      ctx = start_editor("")
      st = open_step4(state(ctx))
      assert current_onboarding(st).steps == [:keys, :appearance, :ai, :integrations]
    end

    test "reopening :setup hydrates managed :mcp_server and preserves untouched value" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      File.write!(config_path, """
      use Minga.Config

      # BEGIN minga onboarding (managed by :setup)
      Elixir.Minga.Config.set(:editing_model, :vim)
      Elixir.Minga.Config.set(:mcp_server, :sessions)
      # END minga onboarding
      """)

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      onb = current_onboarding(st)
      assert onb.integrations.mcp_mode == :sessions
      refute onb.integrations.mcp_touched?

      # Touch only theme; Finish preserves :mcp_server in config.exs.
      st =
        st
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :sessions end
        )

      saved = File.read!(config_path)
      assert saved =~ "Elixir.Minga.Config.set(:mcp_server, :sessions)"
      assert saved =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert current_onboarding(st).finish.phase == :completed
    end
  end

  describe "MCP server mode, summaries, overlay clearing, and Twist preview (AC 2)" do
    test "emits plain-English summaries, Twist tokens, and clears :mcp_server from gui_settings.exs" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(gui_path, "use Minga.Config\nset :mcp_server, :sessions\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:integrations)
        |> OnboardingCommands.set_mcp_server(:read_only)

      model = OnboardingBuilder.build_model(current_onboarding(st), nil, :macos)
      assert model.integrations.mcp_mode == :read_only
      assert model.integrations.mcp_summary =~ "read-only"

      mcp_line = Enum.find(model.config_preview_lines, & &1.is_active_step?)
      assert mcp_line.twist_kind == :single
      assert Enum.map_join(mcp_line.tokens, "", & &1.text) =~ ":mcp_server"

      st =
        OnboardingCommands.finish(st,
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end
        )

      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:mcp_server, :read_only)"
      refute File.read!(gui_path) =~ ":mcp_server"
      assert current_onboarding(st).finish.apply_outcome == :applied
    end

    test "mode increase waiting for extension restart registers harnesses and distinguishes live mode" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      test_pid = self()
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          live_mcp_mode_fun: fn -> :off end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:reconfigured, mode})
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:mcp_applied, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "configured",
                   "target" => "~/.cursor/mcp.json"
                 }
               ]
             }}
          end
        )

      assert_receive {:mcp_applied, ["cursor"]}
      refute_receive {:reconfigured, _}

      finish = current_onboarding(st).finish
      assert finish.phase == :completed
      assert finish.apply_outcome == :saved_for_next_launch
      assert finish.status_text =~ "configured 1 harness"
      assert finish.restart_summary =~ "remains off until restart"
      assert finish.restart_summary =~ "read-only"
      assert finish.can_open_home?
    end

    test "mode increase waiting for restart with no harnesses does not claim harnesses were written" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          live_mcp_mode_fun: fn -> :off end,
          reconfigure_mcp_fun: fn _mode -> {:ok, :read_only} end
        )

      finish = current_onboarding(st).finish
      assert finish.phase == :completed
      assert finish.apply_outcome == :saved_for_next_launch
      refute finish.restart_summary =~ "Harness settings were written"
      assert finish.restart_summary =~ "remains off until restart"
      assert finish.restart_summary =~ "read-only"
    end

    test "mode increase does not reconfigure live MCP or hide reload error when reload is rejected" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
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
          reload_fun: fn -> {:rejected, "syntax error in after.exs"} end,
          live_mcp_mode_fun: fn -> :off end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_mcp_apply, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute_receive {:unexpected_mcp_apply, _}

      finish = current_onboarding(st).finish
      assert finish.phase == :failed
      assert finish.apply_outcome == :rejected
      assert finish.recovery_text =~ "syntax error in after.exs"
      assert current_onboarding(st).integrations.mcp_live_mode == :off
    end

    test "mode increase does not reconfigure live MCP or hide reload error when reload partially fails" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:sessions)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, {:error, "route boom"}, :eval_failed, nil} end,
          live_mcp_mode_fun: fn -> :off end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end
        )

      refute_receive {:unexpected_reconfigure, _}

      finish = current_onboarding(st).finish
      assert finish.phase == :failed
      assert finish.apply_outcome == :partially_applied
      assert finish.recovery_text =~ "route boom"
      assert current_onboarding(st).integrations.mcp_live_mode == :off
    end

    test "runtime :mcp_server broadcast does not broaden live mode while Step 4 Finish is running" do
      ctx = start_editor("")
      st = open_step4(state(ctx))
      onb = Onboarding.set_finish_running(current_onboarding(st), make_ref(), nil)
      st = put_in(st.shell_runtime.state.modal, {:onboarding, onb})

      # Both increased (:sessions) and equal-mode (:off) broadcasts are held while Finish runs.
      scheduler_pid = self()
      st_with_sched = %{st | effect_scheduler: scheduler_pid}

      assert MingaEditor.apply_runtime_config_option(st_with_sched, :mcp_server, :sessions) ==
               st_with_sched

      assert MingaEditor.apply_runtime_config_option(st_with_sched, :mcp_server, :off) ==
               st_with_sched

      refute_receive _, 50
    end

    test "runtime :mcp_server broadcast is held when a conflict modal displaces an active Finish" do
      ctx = start_editor("")
      st = open_step4(state(ctx))
      onb = Onboarding.set_finish_running(current_onboarding(st), make_ref(), nil)
      st = put_in(st.shell_runtime.state.modal, {:onboarding, onb})

      # Simulate a conflict modal preempting onboarding while Finish stays in flight.
      st = OnboardingCommands.teardown_for_preemption(st, onb)
      st = put_in(st.shell_runtime.state.modal, :none)
      st_with_sched = %{st | effect_scheduler: self()}

      assert st.interaction.pending_onboarding_finish.owns_step4_mcp? == true
      assert MingaEditor.step4_finish_owns_mcp?(st_with_sched)

      assert MingaEditor.apply_runtime_config_option(st_with_sched, :mcp_server, :off) ==
               st_with_sched

      assert MingaEditor.apply_runtime_config_option(st_with_sched, :mcp_server, :sessions) ==
               st_with_sched

      refute_receive _, 50
    end

    test "runtime :mcp_server broadcast is NOT suppressed when a 3-step wizard is preempted" do
      ctx = start_editor("")
      dir = tmp_dir()

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          platform: :macos,
          steps: [:keys, :appearance, :ai],
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs"),
          loader_server: nil,
          probe_async?: false
        )

      onb = Onboarding.set_finish_running(current_onboarding(st), make_ref(), nil)
      st = put_in(st.shell_runtime.state.modal, {:onboarding, onb})
      st = OnboardingCommands.teardown_for_preemption(st, onb)
      st = put_in(st.shell_runtime.state.modal, :none)

      assert st.interaction.pending_onboarding_finish.owns_step4_mcp? == false
      refute MingaEditor.step4_finish_owns_mcp?(st)
    end

    test "held increase Retry with partial reload stays held and does not open or register" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :off end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn _mode -> {:error, :bind_failed} end
        )

      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.mcp_held_reason == :increase
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]

      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, {:error, "partial boom"}, :eval_failed, nil} end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute_receive {:unexpected_register, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.mcp_held_reason == :increase
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]
      assert current_onboarding(st).finish.recovery_text =~ "partial boom"
    end

    test "first Apply partial reload preserves pending targets until subsequent applied Retry" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :off end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, {:error, "partial boom"}, :eval_failed, nil} end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute_receive {:unexpected_register, _}
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.mcp_held_reason == :increase
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]

      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn :read_only ->
            Agent.update(live_mode, fn _ -> :read_only end)
            {:ok, :read_only}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:registered_after_retry, targets, Agent.get(live_mode, & &1)})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "cursor", "name" => "Cursor", "status" => "configured"}
               ]
             }}
          end
        )

      assert_receive {:registered_after_retry, ["cursor"], :read_only}
      refute current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).finish.phase == :completed
      assert current_onboarding(st).finish.can_open_home?
    end

    test "failed live mode increase holds harness registration until Retry succeeds" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :off end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn _mode -> {:error, :bind_failed} end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_register, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]
      assert current_onboarding(st).finish.phase == :failed
      assert current_onboarding(st).finish.can_retry?

      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn :read_only ->
            Agent.update(live_mode, fn _ -> :read_only end)
            {:ok, :read_only}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:registered_after_retry, targets, Agent.get(live_mode, & &1)})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "cursor", "name" => "Cursor", "status" => "configured"}
               ]
             }}
          end
        )

      assert_receive {:registered_after_retry, ["cursor"], :read_only}
      refute current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).finish.phase == :completed
    end

    test "reduction executes at Save milestone strictly before reload callback proceeds" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      observed_during_reload = Agent.start_link(fn -> nil end) |> elem(1)

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn :read_only ->
            Agent.update(live_mode, fn _ -> :read_only end)
            {:ok, :read_only}
          end,
          reload_fun: fn ->
            Agent.update(observed_during_reload, fn _ -> Agent.get(live_mode, & &1) end)
            {:evaluated, :ok, nil, nil}
          end
        )

      assert Agent.get(observed_during_reload, & &1) == :read_only
      assert current_onboarding(st).finish.phase == :completed
    end

    test "Apply-only Retry rejects changed config.exs without running MCP or harness effects" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn _mode -> {:error, :bind_failed} end,
          stop_mcp_endpoint_fun: fn ->
            Agent.update(live_mode, fn _ -> :off end)
            :ok
          end
        )

      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?

      # Mutate config.exs on disk before Retry.
      File.write!(config_path, File.read!(config_path) <> "\n# external edit\n")

      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn ->
            send(test_pid, :unexpected_live_mode_check)
            Agent.get(live_mode, & &1)
          end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            Agent.update(live_mode, fn _ -> mode end)
            {:ok, mode}
          end,
          stop_mcp_endpoint_fun: fn ->
            send(test_pid, :unexpected_stop)
            :ok
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive :unexpected_live_mode_check
      refute_receive {:unexpected_reconfigure, _}
      refute_receive :unexpected_stop
      refute_receive {:unexpected_register, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).finish.apply_outcome == :rejected
      refute current_onboarding(st).finish.can_retry?
    end

    test "Sessions -> Read-only alongside extension change confirms reduced mode BEFORE registration" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      events = Agent.start_link(fn -> [] end) |> elem(1)
      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("antigravity")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src -> "Extension declarations changed; restart Minga." end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            Agent.update(events, &[{:reconfigure, mode} | &1])
            Agent.update(live_mode, fn _ -> mode end)
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            observed_mode = Agent.get(live_mode, & &1)
            Agent.update(events, &[{:register, targets, observed_mode} | &1])

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "antigravity", "name" => "Antigravity", "status" => "configured"}
               ]
             }}
          end
        )

      assert Enum.reverse(Agent.get(events, & &1)) == [
               {:reconfigure, :read_only},
               {:register, ["antigravity"], :read_only}
             ]

      assert current_onboarding(st).finish.apply_outcome == :saved_for_next_launch
    end

    test "Sessions -> Off alongside extension change stops access and never registers harnesses" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:off)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src -> "Extension declarations changed; restart Minga." end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn :off ->
            send(test_pid, :reconfigured_off)
            Agent.update(live_mode, fn _ -> :off end)
            {:ok, :off}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      assert_receive :reconfigured_off
      refute_receive {:unexpected_register, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).finish.phase == :completed
    end

    test "downgrade failure stops old endpoint, holds registration, and waits for successful retry" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn _mode -> {:error, :bind_failed} end,
          stop_mcp_endpoint_fun: fn ->
            send(test_pid, :old_endpoint_stopped)
            Agent.update(live_mode, fn _ -> :off end)
            :ok
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:registered_during_failure, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      assert_receive :old_endpoint_stopped
      refute_receive {:registered_during_failure, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]
      assert current_onboarding(st).finish.phase == :failed
      assert current_onboarding(st).finish.can_retry?
      assert current_onboarding(st).finish.can_continue_to_home?

      # Retry succeeds: confirms :read_only before registering held cursor harness.
      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn :read_only ->
            Agent.update(live_mode, fn _ -> :read_only end)
            {:ok, :read_only}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:registered_on_retry, targets, Agent.get(live_mode, & &1)})

            {:ok,
             %{
               "harnesses" => [
                 %{"id" => "cursor", "name" => "Cursor", "status" => "configured"}
               ]
             }}
          end
        )

      assert_receive {:registered_on_retry, ["cursor"], :read_only}
      refute current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).finish.phase == :completed
      assert current_onboarding(st).finish.can_open_home?
    end

    test "failed reduction that stops MCP to :off does not reopen :read_only on partial Retry" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn _mode -> {:error, :bind_failed} end,
          stop_mcp_endpoint_fun: fn ->
            Agent.update(live_mode, fn _ -> :off end)
            :ok
          end
        )

      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]

      # Now live_mode is :off and saved_mode is :read_only (an increase): partial Retry must stay :off.
      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, {:error, "partial boom"}, :eval_failed, nil} end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            Agent.update(live_mode, fn _ -> mode end)
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute_receive {:unexpected_register, _}
      assert Agent.get(live_mode, & &1) == :off
      assert current_onboarding(st).integrations.mcp_registration_held?
      assert current_onboarding(st).integrations.pending_mcp_targets == ["cursor"]
      assert current_onboarding(st).finish.recovery_text =~ "partial boom"
    end

    test "applied reload honors effective :mcp_server override (e.g. after.exs setting :off)" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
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
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          effective_mcp_mode_fun: fn -> :off end,
          live_mcp_mode_fun: fn -> :off end,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute_receive {:unexpected_register, _}
      finish = current_onboarding(st).finish
      assert finish.phase == :completed
      assert finish.apply_outcome == :applied
      assert finish.recovery_text =~ "Effective MCP server mode is off"
      assert finish.recovery_text =~ "sessions"
    end

    test "pre-apply reduction to :read_only followed by :applied :off override reduces to :off without registering" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :mcp_server, :sessions)
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      live_mode = Agent.start_link(fn -> :sessions end) |> elem(1)
      reconfigures = Agent.start_link(fn -> [] end) |> elem(1)
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reload_fun: fn -> {:evaluated, :ok, nil, nil} end,
          effective_mcp_mode_fun: fn -> :off end,
          live_mcp_mode_fun: fn -> Agent.get(live_mode, & &1) end,
          reconfigure_mcp_fun: fn mode ->
            Agent.update(reconfigures, &[mode | &1])
            Agent.update(live_mode, fn _ -> mode end)
            {:ok, mode}
          end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:unexpected_register, targets})
            {:ok, %{"harnesses" => []}}
          end
        )

      assert Enum.reverse(Agent.get(reconfigures, & &1)) == [:read_only, :off]
      assert Agent.get(live_mode, & &1) == :off
      refute_receive {:unexpected_register, _}
      finish = current_onboarding(st).finish
      assert finish.phase == :completed
      assert finish.apply_outcome == :applied
      assert finish.recovery_text =~ "Effective MCP server mode is off"
    end
  end

  describe "file-backed vs CLI-backed MCP harness detection and selective retry (AC 3)" do
    test "keeps file-backed selectable when undetected and blocks missing CLI targets with install_hint" do
      ctx = start_editor("")
      st = open_step4(state(ctx))

      st =
        OnboardingCommands.start_mcp_probe(st,
          mcp_inspect_fun: fn _opts ->
            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "claude",
                   "name" => "Claude Code",
                   "kind" => "cli",
                   "detected" => true,
                   "cli_available" => true
                 },
                 %{
                   "id" => "antigravity",
                   "name" => "Antigravity",
                   "kind" => "json",
                   "detected" => false,
                   "cli_available" => false
                 },
                 %{
                   "id" => "codex",
                   "name" => "Codex",
                   "kind" => "cli",
                   "detected" => false,
                   "cli_available" => false
                 },
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "kind" => "json",
                   "detected" => false,
                   "cli_available" => false
                 }
               ]
             }, "/usr/local/bin/minga-mcp"}
          end
        )

      ref = current_onboarding(st).integrations.mcp_probe_ref
      assert_receive {:onboarding_mcp_probe, ^ref, result}
      st = OnboardingCommands.handle_mcp_probe(st, ref, result)

      by_id = Map.new(current_onboarding(st).integrations.harnesses, &{&1.id, &1})

      assert by_id["claude"].detected?
      assert by_id["claude"].selectable?
      assert by_id["claude"].install_hint == ""

      refute by_id["antigravity"].detected?
      assert by_id["antigravity"].selectable?

      refute by_id["cursor"].detected?
      assert by_id["cursor"].selectable?

      refute by_id["codex"].detected?
      refute by_id["codex"].selectable?
      assert by_id["codex"].install_hint =~ "Codex CLI"

      # Toggling a non-selectable missing CLI target is a no-op.
      st = OnboardingCommands.toggle_mcp_harness(st, "codex")

      refute Enum.find(current_onboarding(st).integrations.harnesses, &(&1.id == "codex")).selected?
    end

    test "mixed harness result retries ONLY failed target and keeps prior configured target" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_mcp_server(:read_only)
        |> OnboardingCommands.start_mcp_probe(
          mcp_inspect_fun: fn _opts ->
            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "claude",
                   "name" => "Claude Code",
                   "kind" => "cli",
                   "detected" => true,
                   "cli_available" => true
                 },
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "kind" => "json",
                   "detected" => false,
                   "cli_available" => false
                 }
               ]
             }, "/usr/local/bin/minga-mcp"}
          end
        )

      ref = current_onboarding(st).integrations.mcp_probe_ref
      assert_receive {:onboarding_mcp_probe, ^ref, probe_result}

      st =
        st
        |> OnboardingCommands.handle_mcp_probe(ref, probe_result)
        |> OnboardingCommands.toggle_mcp_harness("claude")
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:first_apply, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "claude",
                   "name" => "Claude Code",
                   "status" => "configured",
                   "target" => "~/.claude.json"
                 },
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "failed",
                   "error" => "Permission denied"
                 }
               ]
             }}
          end
        )

      assert_receive {:first_apply, ["claude", "cursor"]}
      assert current_onboarding(st).finish.phase == :failed
      assert current_onboarding(st).finish.can_retry?
      assert current_onboarding(st).finish.can_continue_to_home?

      by_id = Map.new(current_onboarding(st).integrations.harnesses, &{&1.id, &1})
      assert by_id["claude"].result == :configured
      assert by_id["cursor"].result == :failed
      assert by_id["cursor"].result_detail == "Permission denied"

      st =
        OnboardingCommands.retry_failed(st,
          loader_server: nil,
          async?: false,
          live_mcp_mode_fun: fn -> :read_only end,
          mcp_apply_fun: fn targets, _opts ->
            send(test_pid, {:retry_apply, targets})

            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "configured",
                   "target" => "~/.cursor/mcp.json"
                 }
               ]
             }}
          end
        )

      assert_receive {:retry_apply, ["cursor"]}
      by_id_after = Map.new(current_onboarding(st).integrations.harnesses, &{&1.id, &1})
      assert by_id_after["claude"].result == :configured
      assert by_id_after["cursor"].result == :configured
      assert current_onboarding(st).finish.phase == :completed
      assert current_onboarding(st).finish.can_open_home?
    end
  end

  describe "SSH target validation, distinct port identities, and post-Home notices (AC 4)" do
    test "keeps dev@box, dev@box:22, and dev@box:2222 distinct and rejects blank/invalid/duplicate targets" do
      ctx = start_editor("")
      st = open_step4(state(ctx))

      # Blank draft blocks add and surfaces exact message on Add click.
      st = OnboardingCommands.remote_host_add(st)
      refute current_onboarding(st).integrations.can_add_remote?

      assert current_onboarding(st).integrations.remote_error ==
               "Enter a valid SSH target like user@devbox or user@host.tailnet."

      # Invalid host string.
      st = OnboardingCommands.remote_host_change(st, "not a valid host!!")
      refute current_onboarding(st).integrations.can_add_remote?

      assert current_onboarding(st).integrations.remote_error ==
               "Enter a valid SSH target like user@devbox or user@host.tailnet."

      # Out-of-range port.
      st = OnboardingCommands.remote_host_change(st, "dev@box:99999")
      refute current_onboarding(st).integrations.can_add_remote?

      assert current_onboarding(st).integrations.remote_error ==
               "Port must be between 1 and 65535."

      # Add dev@box, ssh://dev@box:22, and dev@box:2222 as three distinct identities.
      st =
        st
        |> OnboardingCommands.remote_host_change("dev@box")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.remote_host_change("ssh://dev@box:22")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.remote_host_change("dev@box:2222")
        |> OnboardingCommands.remote_host_add()

      ids = Enum.map(current_onboarding(st).integrations.remote_hosts, & &1.id)
      assert ids == ["dev@box", "dev@box:22", "dev@box:2222"]

      # Duplicate detection catches exact match while leaving other ports allowed.
      st = OnboardingCommands.remote_host_change(st, "ssh://dev@box:22")
      refute current_onboarding(st).integrations.can_add_remote?
      assert current_onboarding(st).integrations.remote_error =~ "already in the list"

      # Removing one port variant keeps the others.
      st = OnboardingCommands.remote_host_remove(st, "dev@box:22")

      assert Enum.map(current_onboarding(st).integrations.remote_hosts, & &1.id) == [
               "dev@box",
               "dev@box:2222"
             ]

      # Now dev@box:22 is valid again.
      assert current_onboarding(st).integrations.can_add_remote?
    end

    test "surface_action 194 dispatches all 6 Step 4 actions and isolates remote input focus" do
      ctx = start_editor("")
      st = open_step4(state(ctx)) |> OnboardingCommands.select_step(:integrations)

      st = GuiActionHandler.dispatch(st, {:surface_action, 194, 1, "set_mcp_server", 2})
      assert current_onboarding(st).integrations.mcp_mode == :sessions

      st =
        GuiActionHandler.dispatch(
          st,
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "cursor"}
        )

      assert Enum.find(current_onboarding(st).integrations.harnesses, &(&1.id == "cursor")).selected?

      st = GuiActionHandler.dispatch(st, {:surface_action, 194, 1, "remote_host_focus", 1})
      assert Onboarding.text_input_focused?(current_onboarding(st))

      # Printable key does not navigate while remote input holds focus.
      {:handled, st} = OnboardingInput.handle_key(st, ?k, 0)
      assert current_onboarding(st).active_step == :integrations

      # Escape blurs without closing the wizard.
      {:handled, st} = OnboardingInput.handle_key(st, 27, 0)
      refute Onboarding.text_input_focused?(current_onboarding(st))
      assert current_onboarding(st) != nil

      st =
        GuiActionHandler.dispatch(
          st,
          {:surface_action_payload, 194, 1, "remote_host_change", 0, 0, "dev@box:2222"}
        )

      st = GuiActionHandler.dispatch(st, {:surface_action, 194, 1, "remote_host_add", 0})

      assert Enum.map(current_onboarding(st).integrations.remote_hosts, & &1.id) == [
               "dev@box:2222"
             ]

      st =
        GuiActionHandler.dispatch(
          st,
          {:surface_action_payload, 194, 1, "remote_host_remove", 0, 0, "dev@box:2222"}
        )

      assert current_onboarding(st).integrations.remote_hosts == []
    end

    test "locks MCP mode and harness edits after Save while keeping them editable after pre-Save failure" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      # Pre-Save failure (config_saved? == false) keeps MCP mode and harness edits enabled.
      pre_save =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:integrations)
        |> OnboardingCommands.set_mcp_server(:sessions)
        |> OnboardingCommands.toggle_mcp_harness("cursor")

      pre_save_failed =
        update_in(pre_save.shell_runtime.state.modal, fn {:onboarding, onb} ->
          {:onboarding, Onboarding.finish_save_error(onb, "Disk full")}
        end)

      refute current_onboarding(pre_save_failed).config_saved?

      pre_save_edited =
        pre_save_failed
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_mcp_server", 1})
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "cursor"}
        )

      assert current_onboarding(pre_save_edited).integrations.mcp_mode == :read_only

      refute Enum.find(
               current_onboarding(pre_save_edited).integrations.harnesses,
               &(&1.id == "cursor")
             ).selected?

      # Post-Save (config_saved? == true) ignores MCP mode and harness surface actions.
      saved =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.select_step(:integrations)
        |> OnboardingCommands.set_mcp_server(:sessions)
        |> OnboardingCommands.toggle_mcp_harness("cursor")
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          restart_reason_fun: fn _src ->
            "Extension declarations changed; restart Minga to apply."
          end,
          live_mcp_mode_fun: fn -> :sessions end,
          mcp_apply_fun: fn _targets, _opts ->
            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "failed",
                   "error" => "Permission denied"
                 }
               ]
             }}
          end
        )

      assert current_onboarding(saved).config_saved?
      assert current_onboarding(saved).integrations.mcp_mode == :sessions

      assert Enum.find(current_onboarding(saved).integrations.harnesses, &(&1.id == "cursor")).selected?

      after_ignored =
        saved
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_mcp_server", 0})
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "cursor"}
        )

      assert current_onboarding(after_ignored).integrations.mcp_mode == :sessions

      assert Enum.find(
               current_onboarding(after_ignored).integrations.harnesses,
               &(&1.id == "cursor")
             ).selected?

      assert current_onboarding(after_ignored).finish.can_retry?
      assert current_onboarding(after_ignored).finish.can_continue_to_home?
    end

    test "Finish hands off added SSH hosts to background bootstrap and surfaces post-Home notices" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_step4(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.remote_host_change("dev@good:22")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.remote_host_change("dev@bad:2222")
        |> OnboardingCommands.remote_host_add()
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false
        )
        |> OnboardingCommands.open_home(
          bootstrap_fun: fn
            "dev@good:22", _opts -> {:ok, %{node: :"minga_server@100.64.0.10"}}
            "dev@bad:2222", _opts -> {:error, {:ssh_command_failed, 255, "Connection refused"}}
          end
        )

      assert current_onboarding(st) == nil

      assert_receive {:onboarding_remote_bootstrap_result, "dev@good:22", ok_result}
      assert_receive {:onboarding_remote_bootstrap_result, "dev@bad:2222", err_result}

      st = OnboardingCommands.handle_remote_bootstrap_result(st, "dev@good:22", ok_result)
      assert NoticeWorkflow.message(st) =~ "Connected remote host dev@good:22"

      st = OnboardingCommands.handle_remote_bootstrap_result(st, "dev@bad:2222", err_result)
      assert NoticeWorkflow.message(st) =~ "Remote setup failed for dev@bad:2222"
      assert Integrations.mcp_summary(:off) =~ "off"
    end

    test "ignores MCP mode and harness edits after Save while keeping pre-Save failure editable" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      # Save succeeds with :sessions and cursor selected.
      saved =
        open_step4(st,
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
          live_mcp_mode_fun: fn -> :sessions end,
          reconfigure_mcp_fun: fn mode -> {:ok, mode} end,
          mcp_apply_fun: fn _targets, _opts ->
            {:ok,
             %{
               "harnesses" => [
                 %{
                   "id" => "cursor",
                   "name" => "Cursor",
                   "status" => "configured",
                   "target" => "~/.cursor/mcp.json"
                 }
               ]
             }}
          end
        )

      assert current_onboarding(saved).config_saved?
      assert current_onboarding(saved).integrations.mcp_mode == :sessions

      assert Enum.find(current_onboarding(saved).integrations.harnesses, &(&1.id == "cursor")).selected?

      # Post-Save surface actions trying to flip MCP mode or toggle a harness are ignored.
      after_edit =
        saved
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_mcp_server", 0})
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "cursor"}
        )
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "antigravity"}
        )

      assert current_onboarding(after_edit).integrations.mcp_mode == :sessions

      assert Enum.find(
               current_onboarding(after_edit).integrations.harnesses,
               &(&1.id == "cursor")
             ).selected?

      refute Enum.find(
               current_onboarding(after_edit).integrations.harnesses,
               &(&1.id == "antigravity")
             ).selected?

      # Pre-Save failure (config_saved? == false) keeps MCP mode and harness checkboxes editable.
      ro_dir = Path.join(dir, "readonly")
      File.mkdir_p!(ro_dir)
      ro_config = Path.join(ro_dir, "config.exs")
      ro_gui = Path.join(ro_dir, "gui_settings.exs")
      File.chmod!(ro_dir, 0o555)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)

      failed_save =
        open_step4(st,
          origin: :setup,
          config_path: ro_config,
          gui_settings_path: ro_gui
        )
        |> OnboardingCommands.set_mcp_server(:sessions)
        |> OnboardingCommands.finish(
          writer_server: writer,
          loader_server: nil,
          async?: false,
          reconfigure_mcp_fun: fn mode ->
            send(test_pid, {:unexpected_reconfigure, mode})
            {:ok, mode}
          end
        )

      refute_receive {:unexpected_reconfigure, _}
      refute current_onboarding(failed_save).config_saved?
      assert current_onboarding(failed_save).finish.phase == :failed
      assert current_onboarding(failed_save).finish.apply_outcome == :pending

      edited_after_fail =
        failed_save
        |> GuiActionHandler.dispatch({:surface_action, 194, 1, "set_mcp_server", 1})
        |> GuiActionHandler.dispatch(
          {:surface_action_payload, 194, 1, "toggle_mcp_harness", 0, 0, "antigravity"}
        )

      assert current_onboarding(edited_after_fail).integrations.mcp_mode == :read_only

      assert Enum.find(
               current_onboarding(edited_after_fail).integrations.harnesses,
               &(&1.id == "antigravity")
             ).selected?
    end
  end

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp open_step4(st, opts \\ []) do
    dir = tmp_dir()

    defaults = [
      origin: :setup,
      platform: :macos,
      steps: [:keys, :appearance, :ai, :integrations],
      config_path: Path.join(dir, "config.exs"),
      gui_settings_path: Path.join(dir, "gui_settings.exs"),
      loader_server: nil,
      probe_async?: false
    ]

    OnboardingCommands.open(st, Keyword.merge(defaults, opts))
  end

  defp current_onboarding(%{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, onb}}}
       }),
       do: onb

  defp current_onboarding(_state), do: nil

  defp tmp_dir do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-onboarding-step4-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
