defmodule MingaEditor.OnboardingTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias Minga.Keymap.Bindings
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding

  describe "strict first-run gating" do
    test "opens only when GUI, no CLI arg, no config.exs/gui_settings.exs, and no prior usage" do
      base = fresh_first_run_facts()
      assert Onboarding.should_auto_open?(base)

      refute Onboarding.should_auto_open?(%{base | backend: :headless})
      refute Onboarding.should_auto_open?(%{base | gui?: false})
      refute Onboarding.should_auto_open?(%{base | storyboard?: true})
      refute Onboarding.should_auto_open?(%{base | driver?: true})
      refute Onboarding.should_auto_open?(%{base | startup_file: "file.ex"})
      refute Onboarding.should_auto_open?(%{base | startup_directory: "lib/"})
      refute Onboarding.should_auto_open?(%{base | known_projects: ["/some/project"]})
    end

    test "skips when config.exs, gui_settings.exs, or saved sessions exist (honoring $XDG_CONFIG_HOME paths)" do
      base = fresh_first_run_facts()

      File.mkdir_p!(Path.dirname(base.config_path))
      File.write!(base.config_path, "use Minga.Config\n")
      refute Onboarding.should_auto_open?(base)
      File.rm!(base.config_path)

      File.mkdir_p!(Path.dirname(base.gui_settings_path))
      File.write!(base.gui_settings_path, "use Minga.Config\n")
      refute Onboarding.should_auto_open?(base)
      File.rm!(base.gui_settings_path)

      File.mkdir_p!(base.session_dir)
      File.write!(Path.join(base.session_dir, "session.json"), "{}")
      refute Onboarding.should_auto_open?(base)
    end

    test "build_first_run_facts/2 reflects MINGA_DRIVER_SOCKET and state.session.storyboard?" do
      ctx = start_editor("", storyboard?: true)
      dir = tmp_dir()
      socket_path = Path.join(dir, "driver.sock")

      facts =
        OnboardingCommands.build_first_run_facts(state(ctx),
          env_fn: fn
            "MINGA_DRIVER_SOCKET" -> socket_path
            _other -> nil
          end,
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs"),
          known_projects: [],
          session_dir: Path.join(dir, "sessions")
        )

      assert facts.storyboard?
      assert facts.driver?
      refute Onboarding.should_auto_open?(facts)

      # With GUI capabilities and nothing on disk, a storyboard session never auto-opens.
      gui_state =
        %{
          state(ctx)
          | frontend: %{
              state(ctx).frontend
              | backend: :gui,
                capabilities: %MingaEditor.Frontend.Capabilities{frontend_type: :native_gui}
            }
        }

      updated =
        OnboardingCommands.maybe_open_first_run(gui_state,
          driver?: false,
          startup_file: nil,
          startup_directory: nil,
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs"),
          known_projects: [],
          session_dir: Path.join(dir, "sessions")
        )

      assert current_onboarding(updated) == nil
    end
  end

  describe ":setup ex command from *home* with no file open" do
    test "executes {:setup, []} even when buffers.active is nil" do
      ctx = start_home_editor()
      assert state(ctx).workspace.buffers.active == nil

      updated = Commands.execute(state(ctx), {:execute_ex_command, {:setup, []}})
      assert %Onboarding{} = onb = current_onboarding(updated)
      assert onb.origin == :setup
      assert onb.steps == [:keys, :appearance]
      assert onb.active_step == :keys
    end

    test "typing :setup from *home* opens onboarding wizard" do
      ctx = start_home_editor()
      assert state(ctx).workspace.buffers.active == nil
      send_keys(ctx, ":setup<CR>")

      assert %Onboarding{} = onb = current_onboarding(state(ctx))
      assert onb.origin == :setup
      assert onb.active_step == :keys
    end
  end

  describe "steps, drafts, live previews, and rollback" do
    test "registers [:keys, :appearance], jumps directly preserving drafts, and shows Finish on final step" do
      ctx = start_editor("")
      st = open_setup(state(ctx))

      st = OnboardingCommands.set_editing_model(st, :cua)

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :macos).nav.next_label ==
               "Next: Appearance"

      st = OnboardingCommands.select_step(st, "appearance")
      onb = current_onboarding(st)
      assert onb.active_step == :appearance
      assert onb.editing_model == :cua
      assert OnboardingBuilder.build_model(onb, nil, :macos).nav.next_label == "Finish"
    end

    test "clamps font size to 6..72 pt and computes custom_font_status case-insensitively" do
      ctx = start_editor("")
      st = open_setup(state(ctx), available_fonts: ["JetBrains Mono", "SF Mono"])

      st = OnboardingCommands.set_font_size(st, 2)
      assert current_onboarding(st).font_size == 6

      st = OnboardingCommands.set_font_size(st, 120)
      assert current_onboarding(st).font_size == 72

      # :font_size_adjust (⌘+ / ⌘- / ⌘0) routes through onboarding with 6..72 bounds.
      st = OnboardingCommands.set_font_size(st, 7)
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :decrease})
      assert current_onboarding(st).font_size == 6
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :decrease})
      assert current_onboarding(st).font_size == 6
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      assert current_onboarding(st).font_size == 7

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :macos).appearance.font_size ==
               7

      st = OnboardingCommands.set_font_size(st, 71)
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      assert current_onboarding(st).font_size == 72
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      assert current_onboarding(st).font_size == 72

      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :reset})

      assert current_onboarding(st).font_size ==
               current_onboarding(st).rollback_snapshot.font_size

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :macos).appearance.font_size ==
               current_onboarding(st).rollback_snapshot.font_size

      st = OnboardingCommands.set_custom_font_change(st, "sf mono")
      assert current_onboarding(st).custom_font_status == :found
      assert Onboarding.effective_font_family(current_onboarding(st)) == "sf mono"

      st = OnboardingCommands.set_custom_font_change(st, "Missing Font")
      assert current_onboarding(st).custom_font_status == :not_found
      assert Onboarding.effective_font_family(current_onboarding(st)) == "monospace"

      st = OnboardingCommands.set_custom_font_change(st, "")
      assert current_onboarding(st).custom_font_status == :empty
    end

    test "pre-selects Custom font when active font_family is absent from detected list and keeps custom theme unselected" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :font_family, "My Custom Mono")
      {:ok, _} = Options.set(opts, :theme, :astrodark)
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st = open_setup(st, available_fonts: ["JetBrains Mono", "SF Mono"])
      onb = current_onboarding(st)
      assert onb.custom_font_selected?
      assert onb.custom_font_text == "My Custom Mono"
      assert onb.custom_font_status == :not_found

      custom_theme_onb = %{onb | theme: :my_custom_theme}
      model = OnboardingBuilder.build_model(custom_theme_onb, nil, :macos)
      assert Enum.all?(model.appearance.theme_options, &(not &1.selected?))
    end

    test "reopening :setup with unavailable JetBrains Mono enters Custom font fallback instead of marking it selected" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :font_family, "JetBrains Mono")
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st = open_setup(st, available_fonts: ["Menlo"])
      onb = current_onboarding(st)

      assert onb.custom_font_selected?
      assert onb.custom_font_text == "JetBrains Mono"
      assert onb.custom_font_status == :not_found
      assert Enum.all?(Onboarding.font_options(onb), &(not &1.selected?))
      assert Enum.map(Onboarding.font_options(onb), & &1.name) == ["Menlo"]

      model = OnboardingBuilder.build_model(onb, nil, :macos)
      assert model.appearance.custom_font_selected?

      assert model.appearance.custom_font_status_text ==
               "Font not found on this machine; previewing fallback"
    end
  end

  describe "text-input focus isolation" do
    test "printable keys, Backspace, Esc, and Enter stay isolated inside custom font input" do
      ctx = start_editor("")

      st =
        open_setup(state(ctx), available_fonts: ["Menlo", "JetBrains Mono"])
        |> OnboardingCommands.set_font_family("JetBrains Mono")
        |> OnboardingCommands.set_custom_font_change("")
        |> OnboardingCommands.select_step(:appearance)
        |> OnboardingCommands.set_custom_font_focus(true)

      {:handled, st} = OnboardingInput.handle_key(st, ?A, 0)
      {:handled, st} = OnboardingInput.handle_key(st, ?B, 0)
      assert current_onboarding(st).custom_font_text == "AB"

      # Backspace deletes only a character, never moves back to Step 1
      {:handled, st} = OnboardingInput.handle_key(st, 127, 0)
      assert current_onboarding(st).custom_font_text == "A"
      assert current_onboarding(st).active_step == :appearance

      # Enter blurs without finishing/closing
      {:handled, st} = OnboardingInput.handle_key(st, 13, 0)
      assert %Onboarding{} = onb = current_onboarding(st)
      refute onb.custom_font_focused?

      # Re-focus and press Esc: blurs without closing the wizard
      st = OnboardingCommands.set_custom_font_focus(st, true)
      {:handled, st} = OnboardingInput.handle_key(st, 27, 0)
      assert %Onboarding{} = onb = current_onboarding(st)
      refute onb.custom_font_focused?
    end

    test "ignores arrow keys, PUA codepoints, surrogates, and out-of-range scalars without crashing" do
      ctx = start_editor("")

      st =
        open_setup(state(ctx), available_fonts: ["Menlo", "JetBrains Mono"])
        |> OnboardingCommands.set_font_family("JetBrains Mono")
        |> OnboardingCommands.set_custom_font_change("SF Mono")
        |> OnboardingCommands.select_step(:appearance)
        |> OnboardingCommands.set_custom_font_focus(true)

      for cp <- [0xF700, 0xF701, 0xF8FF, 57_344, 57_352, 63_743, 0xD800, 0xDFFF, 0x110000] do
        assert {:handled, next} = OnboardingInput.handle_key(st, cp, 0)
        assert current_onboarding(next).custom_font_text == "SF Mono"
      end
    end

    test "j/k and arrow keys cycle bundled themes on Appearance when no text input is focused" do
      ctx = start_editor("")

      st =
        open_setup(state(ctx))
        |> OnboardingCommands.select_step(:appearance)
        |> OnboardingCommands.set_theme(:catppuccin_frappe)

      {:handled, st} = OnboardingInput.handle_key(st, ?j, 0)
      assert current_onboarding(st).theme == :catppuccin_latte

      {:handled, st} = OnboardingInput.handle_key(st, 0xF701, 0)
      assert current_onboarding(st).theme == :astrodark

      {:handled, st} = OnboardingInput.handle_key(st, ?j, 0)
      assert current_onboarding(st).theme == :catppuccin_frappe

      {:handled, st} = OnboardingInput.handle_key(st, ?k, 0)
      assert current_onboarding(st).theme == :astrodark

      {:handled, st} = OnboardingInput.handle_key(st, 0xF700, 0)
      assert current_onboarding(st).theme == :catppuccin_latte
    end
  end

  describe "platform-gated copy and shortcuts" do
    test "emits font_zoom_hint only on :macos and ⌃ chords with zero ⌘ on :gtk4" do
      ctx = start_editor("")
      st = open_setup(state(ctx))
      st = OnboardingCommands.set_editing_model(st, :cua)
      onb = current_onboarding(st)

      macos_model = OnboardingBuilder.build_model(onb, nil, :macos)
      gtk4_model = OnboardingBuilder.build_model(onb, nil, :gtk4)

      assert macos_model.appearance.font_zoom_hint == "⌘+ and ⌘- zoom live anytime"
      assert gtk4_model.appearance.font_zoom_hint == ""
      assert gtk4_model.nav.footer_move_key == "↑↓"

      assert Enum.find(
               macos_model.keys.preview_rows,
               &(&1.description == "Keep or reject Minga's edit at cursor")
             ).key == "⌘↩ / ⌘⌫"

      assert Enum.find(
               gtk4_model.keys.preview_rows,
               &(&1.description == "Keep or reject Minga's edit at cursor")
             ).key == "⌃↩ / ⌃⌫"

      vim_model =
        st
        |> OnboardingCommands.set_editing_model(:vim)
        |> current_onboarding()
        |> OnboardingBuilder.build_model(nil, :macos)

      assert Enum.find(
               vim_model.keys.preview_rows,
               &(&1.description == "Keep or reject Minga's edit at cursor")
             ).key == "y / n"

      gtk4_cua_keys =
        Enum.map(gtk4_model.keys.preview_rows, & &1.key) ++
          Enum.map(gtk4_model.keys.palette_items, & &1.key)

      assert Enum.any?(gtk4_cua_keys, &String.contains?(&1, "⌃"))
      assert Enum.all?(gtk4_cua_keys, &(not String.contains?(&1, "⌘")))
    end

    test "Appearance sample_lines include complete 6-line retry.ex with >=, |>, !=, and -> operators" do
      lines = Onboarding.sample_lines()
      assert Enum.map(lines, & &1.line_number) == [41, 42, 43, 44, 45, 46]
      assert Enum.map(lines, & &1.twist_kind) == [:none, :head, :body, :last, :none, :none]

      line_texts =
        Enum.map(lines, fn line ->
          Enum.map_join(line.tokens, "", & &1.text)
        end)

      assert line_texts == [
               "def classify(status, headers) when status >= 429 do",
               "  headers |> retry_after_ms() |> case do",
               "    {:ok, ms} when ms != 0 -> {:retry_in, ms}",
               "    :none -> {:backoff, jitter()}",
               "  end",
               "end"
             ]
    end

    test "window title and modeline show Setup, Welcome, and step count while onboarding is open" do
      ctx = start_home_editor()
      st = open_setup(state(ctx))

      assert MingaEditor.Title.format_gui(st) == "minga · Setup"

      input = MingaEditor.RenderPipeline.Input.from_editor_state(st)
      assert MingaEditor.Title.format_gui(input) == "minga · Setup"

      data1 = MingaEditor.StatusBar.Data.from_state(st)

      segs1 =
        MingaEditor.Shell.Traditional.Modeline.gui_segments(
          MingaEditor.StatusBar.Data.to_modeline_data(data1)
        )

      assert Enum.any?(
               segs1.left,
               &(&1.id == :filename and &1.text == "Welcome" and is_nil(&1.icon))
             )

      assert Enum.map(segs1.right, &{&1.id, &1.text}) == [{:position, "1 of 2"}]

      st2 = OnboardingCommands.select_step(st, "appearance")
      data2 = MingaEditor.StatusBar.Data.from_state(st2)

      segs2 =
        MingaEditor.Shell.Traditional.Modeline.gui_segments(
          MingaEditor.StatusBar.Data.to_modeline_data(data2)
        )

      assert Enum.any?(
               segs2.left,
               &(&1.id == :filename and &1.text == "Welcome" and is_nil(&1.icon))
             )

      assert Enum.map(segs2.right, &{&1.id, &1.text}) == [{:position, "2 of 2"}]
    end

    test "opening :setup from a file sets Setup title, restores file title on cancel, and preserves global alerts" do
      dir = Path.join(tmp_dir(), "example")
      file_path = Path.join(dir, "retry.ex")
      config_path = Path.join(dir, "config.exs")
      ctx = start_editor("hello\n", file_path: file_path)
      base_state = state(ctx)
      file_title = MingaEditor.Title.format_gui(base_state)
      assert file_title == "retry.ex — example"

      failure = Minga.Config.LoadFailure.new(config_path, "syntax error", nil, "unexpected token")

      alerted = %{
        base_state
        | feedback: %{base_state.feedback | config_problem: {failure, nil}}
      }

      st = open_setup(alerted)
      assert MingaEditor.Title.format_gui(st) == "minga · Setup"

      data = MingaEditor.StatusBar.Data.from_state(st)

      # Ensure a pending task needing attention survives StatusBar.Data.from_state -> Modeline.gui_segments.
      modeline_data =
        data
        |> MingaEditor.StatusBar.Data.to_modeline_data()
        |> Map.put(:session_agents, %{needs_you_count: 1})

      segs = MingaEditor.Shell.Traditional.Modeline.gui_segments(modeline_data)

      assert Enum.any?(segs.left, &(&1.id == :needs_you and &1.text == "1 needs you"))

      assert Enum.any?(
               segs.left,
               &(&1.id == :filename and &1.text == "Welcome" and is_nil(&1.icon))
             )

      assert Enum.any?(segs.left, &(&1.id == :problem and &1.text == "config: defaults"))
      assert Enum.map(segs.right, &{&1.id, &1.text}) == [{:position, "1 of 2"}]

      cancelled = OnboardingCommands.cancel(st)
      assert MingaEditor.Title.format_gui(cancelled) == file_title
    end

    test "opening :setup preserves persistent parser and remote-host failures in the modeline" do
      ctx = start_home_editor()
      base_state = state(ctx)

      feedback =
        MingaEditor.State.Feedback.report_remote_upgrade_required(
          base_state.feedback,
          "dev-gpu",
          :api_mismatch
        )

      degraded = %{
        base_state
        | parser: %{base_state.parser | parser_status: :unavailable},
          feedback: feedback
      }

      st = open_setup(degraded)
      data = MingaEditor.StatusBar.Data.from_state(st)

      segs =
        MingaEditor.Shell.Traditional.Modeline.gui_segments(
          MingaEditor.StatusBar.Data.to_modeline_data(data)
        )

      assert Enum.any?(segs.left, &(&1.id == :problem and &1.text == "Parser failed"))
      assert Enum.any?(segs.left, &(&1.id == :problem and &1.text == "dev-gpu: upgrade required"))

      assert Enum.any?(
               segs.left,
               &(&1.id == :filename and &1.text == "Welcome" and is_nil(&1.icon))
             )

      assert Enum.map(segs.right, &{&1.id, &1.text}) == [{:position, "1 of 2"}]
    end

    test "Vim preview omits unbound commands instead of inventing default chords and reflects custom bindings" do
      ctx = start_editor("")
      st = open_setup(state(ctx))
      st = OnboardingCommands.set_editing_model(st, :vim)
      onb = current_onboarding(st)

      # Only :task_review is bound (to a custom sequence); :project_new is deliberately unbound.
      trie =
        Bindings.new()
        |> Bindings.bind([{?r, 0}, {?v, 0}], :task_review, "Review")

      model = OnboardingBuilder.build_model(onb, trie, :macos)

      assert Enum.find(
               model.keys.preview_rows,
               &(&1.description == "Create a new project with git init")
             ).key == ""

      assert Enum.find(model.keys.palette_items, &(&1.label == "New project")).key == ""

      assert Enum.find(
               model.keys.preview_rows,
               &(&1.description == "Open Minga review beside your code")
             ).key == "SPC r v"

      assert Enum.find(model.keys.palette_items, &(&1.label == "Review")).key == "r v"

      for missing <- [nil, Bindings.new()] do
        empty_model = OnboardingBuilder.build_model(onb, missing, :macos)

        assert Enum.find(
                 empty_model.keys.preview_rows,
                 &(&1.description == "Create a new project with git init")
               ).key == ""

        assert Enum.find(empty_model.keys.palette_items, &(&1.label == "New project")).key == ""

        assert Enum.find(
                 empty_model.keys.preview_rows,
                 &(&1.description == "Open Minga review beside your code")
               ).key == ""

        assert Enum.find(empty_model.keys.palette_items, &(&1.label == "Review")).key == ""
      end
    end

    test "cancel and skip preserve newer live Options edits made outside Setup while reverting wizard-only previews" do
      ctx = start_home_editor()
      opts = start_supervised!({Options, name: nil})
      assert {:ok, _} = Options.set(opts, :font_size, 13)
      assert {:ok, _} = Options.set(opts, :theme, :catppuccin_frappe)
      assert {:ok, _} = Options.set(opts, :font_ligatures, true)

      base = state(ctx)
      base = %{base | interaction: %{base.interaction | options_server: opts}}

      st =
        open_setup(base)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(15)

      assert Options.get(opts, :theme) == :astrodark
      assert Options.get(opts, :font_size) == 15

      # External Settings change after Setup opened (and after wizard preview) sets font_size to 17.
      assert {:ok, _} = Options.set(opts, :font_size, 17)

      # Toggling a different Setup control must not clobber the external font_size 17.
      st = OnboardingCommands.set_font_ligatures(st, false)
      assert Options.get(opts, :font_size) == 17
      assert Options.get(opts, :font_ligatures) == false

      cancelled = OnboardingCommands.cancel(st)
      assert current_onboarding(cancelled) == nil
      assert Options.get(opts, :font_size) == 17
      assert cancelled.appearance.font_size_override == nil
      assert Options.get(opts, :theme) == :catppuccin_frappe
      assert Options.get(opts, :font_ligatures) == true

      # Skip on :setup follows the same selective restore contract.
      st2 =
        open_setup(cancelled)
        |> OnboardingCommands.set_theme(:astrodark)

      assert {:ok, _} = Options.set(opts, :font_size, 19)
      skipped = OnboardingCommands.skip(st2)
      assert current_onboarding(skipped) == nil
      assert Options.get(opts, :font_size) == 19
      assert skipped.appearance.font_size_override == nil
      assert Options.get(opts, :theme) == :catppuccin_frappe
    end

    test "cancel and skip preserve latest external Settings baseline even when the same control is previewed again in Setup" do
      ctx = start_home_editor()
      opts = start_supervised!({Options, name: nil})
      assert {:ok, _} = Options.set(opts, :font_size, 13)
      assert {:ok, _} = Options.set(opts, :theme, :catppuccin_frappe)

      base = state(ctx)
      base = %{base | interaction: %{base.interaction | options_server: opts}}

      # Case 1: 13 -> preview 15 -> external 17 -> preview 19 -> cancel -> reverts to 17 (not 13).
      st1 =
        open_setup(base)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(15)

      assert {:ok, _} = Options.set(opts, :font_size, 17)
      st1 = OnboardingCommands.set_font_size(st1, 19)
      assert Options.get(opts, :font_size) == 19

      cancelled1 = OnboardingCommands.cancel(st1)
      assert current_onboarding(cancelled1) == nil
      assert Options.get(opts, :font_size) == 17
      assert cancelled1.appearance.font_size_override == nil
      assert Options.get(opts, :theme) == :catppuccin_frappe

      # Case 2: 17 -> preview 19 -> external 21 -> cancel -> keeps newer 21.
      st2 =
        open_setup(cancelled1)
        |> OnboardingCommands.set_font_size(19)

      assert {:ok, _} = Options.set(opts, :font_size, 21)

      cancelled2 = OnboardingCommands.cancel(st2)
      assert current_onboarding(cancelled2) == nil
      assert Options.get(opts, :font_size) == 21
      assert cancelled2.appearance.font_size_override == nil

      # Case 3: Skip on :setup after re-previewing the same externally edited control -> restores 23.
      assert {:ok, _} = Options.set(opts, :font_size, 13)

      st3 =
        open_setup(cancelled2)
        |> OnboardingCommands.set_font_size(15)

      assert {:ok, _} = Options.set(opts, :font_size, 23)
      st3 = OnboardingCommands.set_font_size(st3, 25)
      skipped = OnboardingCommands.skip(st3)
      assert current_onboarding(skipped) == nil
      assert Options.get(opts, :font_size) == 23
      assert skipped.appearance.font_size_override == nil
    end
  end

  describe "surface_action decoding and dispatch for onboarding (194)" do
    test "decodes and dispatches set_available_fonts splitting, trimming, and filtering empties" do
      raw = "  JetBrains Mono \n\n SF Mono\n   \nFira Code"
      action = "set_available_fonts"

      assert {:ok, {:surface_action_payload, 194, 1, "set_available_fonts", 0, 0, ^raw}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_surface_action_payload(),
                 <<194::8, 1::64, byte_size(action)::8, action::binary, 0::64, 0::64,
                   byte_size(raw)::16, raw::binary>>
               )

      ctx = start_home_editor()
      opened = OnboardingCommands.open(state(ctx), origin: :setup)

      updated =
        GuiActionHandler.dispatch(
          opened,
          {:surface_action_payload, 194, 1, "set_available_fonts", 0, 0, raw}
        )

      assert {:onboarding, onboarding} = updated.shell_runtime.state.modal
      assert onboarding.available_fonts == ["JetBrains Mono", "SF Mono", "Fira Code"]
    end

    test "ignores mismatched offer on surface 194 without changing onboarding state" do
      ctx = start_home_editor()
      opened = OnboardingCommands.open(state(ctx), origin: :setup)
      assert {:onboarding, initial} = opened.shell_runtime.state.modal

      after_next = GuiActionHandler.dispatch(opened, {:surface_action, 194, 2, "next", 0})

      after_theme =
        GuiActionHandler.dispatch(
          opened,
          {:surface_action_payload, 194, 2, "set_theme", 0, 0, "astrodark"}
        )

      after_fonts =
        GuiActionHandler.dispatch(
          opened,
          {:surface_action_payload, 194, 2, "set_available_fonts", 0, 0, "Menlo\nFira Code"}
        )

      assert after_next.shell_runtime.state.modal == {:onboarding, initial}
      assert after_theme.shell_runtime.state.modal == {:onboarding, initial}
      assert after_fonts.shell_runtime.state.modal == {:onboarding, initial}
    end
  end

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp start_home_editor do
    ctx = start_editor("")

    Minga.Test.Call.replace_state(ctx.editor, fn st ->
      ws = st.workspace
      %{st | workspace: %{ws | buffers: %{ws.buffers | active: nil, list: []}}}
    end)

    ctx
  end

  defp open_setup(st, opts \\ []) do
    dir = tmp_dir()

    OnboardingCommands.open(
      st,
      Keyword.merge(
        [
          origin: :setup,
          config_path: Path.join(dir, "config.exs"),
          gui_settings_path: Path.join(dir, "gui_settings.exs")
        ],
        opts
      )
    )
  end

  defp current_onboarding(%{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
       }),
       do: onb

  defp current_onboarding(_state), do: nil

  defp fresh_first_run_facts do
    dir = tmp_dir()

    %{
      backend: :gui,
      gui?: true,
      startup_file: nil,
      startup_directory: nil,
      config_path: Path.join(dir, "config.exs"),
      gui_settings_path: Path.join(dir, "gui_settings.exs"),
      known_projects: [],
      session_dir: Path.join(dir, "sessions"),
      storyboard?: false,
      driver?: false
    }
  end

  defp tmp_dir do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(System.tmp_dir!(), "minga-onboarding-test-#{suffix}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end
end
