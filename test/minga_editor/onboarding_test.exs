defmodule MingaEditor.OnboardingTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Keymap.Bindings
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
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
      send_keys_sync(ctx, ":setup<CR>")

      assert %Onboarding{} = onb = current_onboarding(state(ctx))
      assert onb.origin == :setup
      assert onb.active_step == :keys
    end
  end

  describe "steps, drafts, live previews, and rollback" do
    test "registers [:keys, :appearance, :ai, :integrations, :extras] on macOS, jumps directly preserving drafts, and shows Finish on final step" do
      ctx = start_editor("")
      st = open_setup(state(ctx), platform: :macos)

      st = OnboardingCommands.set_editing_model(st, :cua)

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :macos).nav.next_label ==
               "Next: Appearance"

      st = OnboardingCommands.select_step(st, "appearance")
      onb = current_onboarding(st)
      assert onb.active_step == :appearance
      assert onb.editing_model == :cua

      assert OnboardingBuilder.build_model(onb, nil, :macos).nav.next_label ==
               "Next: AI and models"

      st = OnboardingCommands.select_step(st, "ai")
      onb = current_onboarding(st)
      assert onb.active_step == :ai
      assert onb.editing_model == :cua

      assert OnboardingBuilder.build_model(onb, nil, :macos).nav.next_label ==
               "Next: Integrations"

      st = OnboardingCommands.select_step(st, "integrations")
      onb = current_onboarding(st)
      assert onb.active_step == :integrations
      assert onb.editing_model == :cua

      assert OnboardingBuilder.build_model(onb, nil, :macos).nav.next_label ==
               "Next: Extras"

      st = OnboardingCommands.select_step(st, "extras")
      onb = current_onboarding(st)
      assert onb.active_step == :extras
      assert onb.editing_model == :cua
      assert OnboardingBuilder.build_model(onb, nil, :macos).nav.next_label == "Finish"
    end

    test "registers [:keys, :appearance, :ai, :integrations, :extras] on GTK4 and updates preceding footers" do
      ctx = start_editor("")
      st = open_setup(state(ctx), platform: :gtk4)

      assert current_onboarding(st).steps == [:keys, :appearance, :ai, :integrations, :extras]

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4).nav.next_label ==
               "Next: Appearance"

      st = OnboardingCommands.select_step(st, "appearance")

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4).nav.next_label ==
               "Next: AI and models"

      st = OnboardingCommands.select_step(st, "ai")

      assert OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4).nav.next_label ==
               "Next: Integrations"

      st = OnboardingCommands.select_step(st, "integrations")
      assert current_onboarding(st).active_step == :integrations
      int_model = OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4)
      assert int_model.header.status_label == "4 of 5"
      assert int_model.nav.next_label == "Next: Extras"

      st = OnboardingCommands.select_step(st, "extras")
      assert current_onboarding(st).active_step == :extras
      extras_model = OnboardingBuilder.build_model(current_onboarding(st), nil, :gtk4)
      assert extras_model.header.status_label == "5 of 5"
      assert extras_model.nav.next_label == "Finish"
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

      # Two consecutive relative increments from 13 pt (mixing menu zoom and stepper) save 15 pt on Finish.
      writer =
        start_supervised!({Writer, name: nil, path: current_onboarding(st).gui_settings_path})

      st = OnboardingCommands.set_font_size(st, 13)
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      assert current_onboarding(st).font_size == 15
      config_path = current_onboarding(st).config_path

      _st =
        OnboardingCommands.finish(%{st | effect_scheduler: nil}, writer_server: writer)

      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:font_size, 15)"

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

    test "first-run on Linux without Menlo reconciles to a real available font so dropdown, preview, and saved config agree" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      assert Options.get(opts, :font_family) == "Menlo"
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      st = OnboardingCommands.set_available_fonts(st, ["DejaVu Sans Mono", "Fira Code"])
      onb = current_onboarding(st)

      assert onb.font_family == "DejaVu Sans Mono"
      refute onb.custom_font_selected?
      assert Onboarding.effective_font_family(onb) == "DejaVu Sans Mono"
      assert Onboarding.persisted_font_family(onb) == "DejaVu Sans Mono"
      assert Options.get(opts, :font_family) == "DejaVu Sans Mono"

      model = OnboardingBuilder.build_model(onb, nil, :gtk4)
      assert model.appearance.font_family == "DejaVu Sans Mono"

      assert Enum.map(model.appearance.font_options, &{&1.name, &1.bundled?, &1.selected?}) == [
               {"DejaVu Sans Mono", false, true},
               {"Fira Code", false, false}
             ]

      assert Enum.any?(model.config_preview_lines, fn line ->
               Enum.map_join(line.tokens, & &1.text) =~ ~s(set :font_family, "DejaVu Sans Mono")
             end)

      st = OnboardingCommands.finish(st, writer_server: writer, loader_server: nil, async?: false)
      assert current_onboarding(st) == nil

      assert File.read!(config_path) =~
               ~s|Elixir.Minga.Config.set(:font_family, "DejaVu Sans Mono")|
    end

    test "first-run with pre-populated available_fonts and zero-font fallback both match preview and saved setting" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st_with_fonts =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: Path.join(tmp_dir(), "config.exs"),
          gui_settings_path: Path.join(tmp_dir(), "gui_settings.exs"),
          available_fonts: ["Liberation Mono", "Noto Sans Mono"]
        )

      onb_fonts = current_onboarding(st_with_fonts)
      assert onb_fonts.font_family == "Liberation Mono"
      assert Options.get(opts, :font_family) == "Liberation Mono"

      {:ok, _} = Options.set(opts, :font_family, "Menlo")

      st_with_menlo =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: Path.join(tmp_dir(), "config.exs"),
          gui_settings_path: Path.join(tmp_dir(), "gui_settings.exs"),
          available_fonts: ["Fira Code", "Menlo"]
        )

      assert current_onboarding(st_with_menlo).font_family == "Menlo"

      {:ok, _} = Options.set(opts, :font_family, "Menlo")

      empty_dir = tmp_dir()
      empty_config_path = Path.join(empty_dir, "config.exs")
      empty_gui_path = Path.join(empty_dir, "gui_settings.exs")

      empty_writer =
        start_supervised!({Writer, name: nil, path: empty_gui_path, debounce_ms: 10_000})

      st_empty =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: empty_config_path,
          gui_settings_path: empty_gui_path
        )
        |> OnboardingCommands.set_available_fonts([])

      onb_empty = current_onboarding(st_empty)
      assert onb_empty.font_family == "monospace"
      refute onb_empty.custom_font_selected?
      assert Onboarding.effective_font_family(onb_empty) == "monospace"
      assert Onboarding.persisted_font_family(onb_empty) == "monospace"
      assert Options.get(opts, :font_family) == "monospace"

      empty_model = OnboardingBuilder.build_model(onb_empty, nil, :gtk4)

      assert Enum.map(
               empty_model.appearance.font_options,
               &{&1.name, &1.bundled?, &1.installed?, &1.selected?}
             ) == [{"monospace", false, false, true}]

      # Switching to Custom font… keeps "monospace" in font_options so the user can return to it.
      st_empty_custom = OnboardingCommands.set_font_family(st_empty, "")

      assert Enum.map(
               Onboarding.font_options(current_onboarding(st_empty_custom)),
               &{&1.name, &1.selected?}
             ) == [{"monospace", false}]

      st_empty =
        OnboardingCommands.finish(st_empty,
          writer_server: empty_writer,
          loader_server: nil,
          async?: false
        )

      assert current_onboarding(st_empty) == nil

      assert File.read!(empty_config_path) =~
               ~s|Elixir.Minga.Config.set(:font_family, "monospace")|

      assert Options.get(opts, :font_family) == "monospace"

      # Reopening :setup with saved "monospace" keeps it selected without flagging :not_found.
      reopened_empty =
        OnboardingCommands.open(st_empty,
          origin: :setup,
          config_path: empty_config_path,
          gui_settings_path: empty_gui_path
        )
        |> OnboardingCommands.set_available_fonts([])

      reopened_empty_onb = current_onboarding(reopened_empty)
      assert reopened_empty_onb.font_family == "monospace"
      refute reopened_empty_onb.custom_font_selected?
      assert reopened_empty_onb.custom_font_status == :empty

      assert Enum.map(
               Onboarding.font_options(reopened_empty_onb),
               &{&1.name, &1.selected?}
             ) == [{"monospace", true}]

      # Reopening :setup with saved "monospace" when system fonts later exist also keeps it selected.
      reopened_with_fonts =
        OnboardingCommands.open(st_empty,
          origin: :setup,
          config_path: empty_config_path,
          gui_settings_path: empty_gui_path
        )
        |> OnboardingCommands.set_available_fonts(["DejaVu Sans Mono", "Fira Code"])

      reopened_with_fonts_onb = current_onboarding(reopened_with_fonts)
      assert reopened_with_fonts_onb.font_family == "monospace"
      refute reopened_with_fonts_onb.custom_font_selected?
      assert reopened_with_fonts_onb.custom_font_status == :empty

      assert Enum.map(
               Onboarding.font_options(reopened_with_fonts_onb),
               &{&1.name, &1.selected?}
             ) == [
               {"DejaVu Sans Mono", false},
               {"Fira Code", false},
               {"monospace", true}
             ]
    end

    test "marks no coding font bundled when the distribution does not ship it" do
      assert Onboarding.bundled_fonts() == []

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        open_setup(st)
        |> OnboardingCommands.set_available_fonts(["Fira Code", "JetBrains Mono"])

      options = Onboarding.font_options(current_onboarding(st))

      assert Enum.map(options, &{&1.name, &1.bundled?, &1.installed?}) == [
               {"Fira Code", false, true},
               {"JetBrains Mono", false, true}
             ]
    end

    test "custom unavailable font shows fallback status and reopening :setup represents the same choice" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_available_fonts(["DejaVu Sans Mono", "Fira Code"])
        |> OnboardingCommands.set_font_family("")
        |> OnboardingCommands.set_custom_font_change("My Missing Mono")

      onb = current_onboarding(st)
      assert onb.custom_font_selected?
      assert onb.custom_font_text == "My Missing Mono"
      assert onb.custom_font_status == :not_found
      assert Onboarding.effective_font_family(onb) == "monospace"
      assert Onboarding.persisted_font_family(onb) == "My Missing Mono"

      st = OnboardingCommands.finish(st, writer_server: writer, loader_server: nil, async?: false)
      assert current_onboarding(st) == nil

      assert File.read!(config_path) =~
               ~s|Elixir.Minga.Config.set(:font_family, "My Missing Mono")|

      assert Options.get(opts, :font_family) == "My Missing Mono"

      reopened =
        OnboardingCommands.open(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_available_fonts(["DejaVu Sans Mono", "Fira Code"])

      reopened_onb = current_onboarding(reopened)
      assert reopened_onb.custom_font_selected?
      assert reopened_onb.custom_font_text == "My Missing Mono"
      assert reopened_onb.custom_font_status == :not_found
      assert Onboarding.effective_font_family(reopened_onb) == "monospace"
      assert Onboarding.persisted_font_family(reopened_onb) == "My Missing Mono"
      assert Options.get(opts, :font_family) == "monospace"

      model = OnboardingBuilder.build_model(reopened_onb, nil, :gtk4)
      assert model.appearance.custom_font_selected?
      assert model.appearance.custom_font_text == "My Missing Mono"
      assert model.appearance.custom_font_status == :not_found

      assert model.appearance.custom_font_status_text ==
               "Font not found on this machine; previewing fallback"
    end

    test "reopening :setup with non-ASCII font casing selects the canonical installed option" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_available_fonts(["Büro Mono", "Fira Code"])
        |> OnboardingCommands.set_font_family("")
        |> OnboardingCommands.set_custom_font_change("büro mono")
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st) == nil
      assert Options.get(opts, :font_family) == "büro mono"

      reopened =
        OnboardingCommands.open(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_available_fonts(["Büro Mono", "Fira Code"])

      reopened_onb = current_onboarding(reopened)
      refute reopened_onb.custom_font_selected?
      model = OnboardingBuilder.build_model(reopened_onb, nil, :gtk4)

      assert Enum.map(model.appearance.font_options, &{&1.name, &1.selected?}) == [
               {"Büro Mono", true},
               {"Fira Code", false}
             ]
    end

    test ":setup cancel restores pre-wizard options and leaves disk untouched" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_frappe\n"
      File.write!(config_path, original)

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :editing_model, :vim)
      {:ok, _} = Options.set(opts, :font_size, 13)
      st = %{state(ctx) | interaction: %{state(ctx).interaction | options_server: opts}}

      st =
        OnboardingCommands.open(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      st =
        st
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_font_size(22)
        |> OnboardingCommands.cancel()

      assert current_onboarding(st) == nil
      assert Options.get(opts, :editing_model) == :vim
      assert Options.get(opts, :font_size) == 13
      assert File.read!(config_path) == original
      refute File.exists?(gui_path)
    end

    test "first-run skip writes minimal default config.exs before closing" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )

      st = OnboardingCommands.skip(st)
      assert current_onboarding(st) == nil
      assert File.read!(config_path) == OnboardingWriter.generate_minimal_default()
    end

    test "Finish writes config.exs and synchronously clears gui_settings.exs keys" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :font_size, 19\nset :wrap, true\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(15)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:font_size, 15)"

      gui_content = File.read!(gui_path)
      refute gui_content =~ "set :theme"
      refute gui_content =~ "set :font_size"
      assert gui_content =~ "set :wrap, true"
    end

    test "Finish rolls back pre-existing config.exs when clear_options fails so Esc leaves both untouched" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      original = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original)

      blocker = Path.join(dir, "not_a_dir")
      File.write!(blocker, "file")
      gui_path = Path.join(blocker, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error != ""
      assert File.read!(config_path) == original

      st = OnboardingCommands.cancel(st)
      assert current_onboarding(st) == nil
      assert File.read!(config_path) == original
    end

    test "Finish deletes newly created config.exs when clear_options fails" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")

      blocker = Path.join(dir, "not_a_dir")
      File.write!(blocker, "file")
      gui_path = Path.join(blocker, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error != ""
      refute File.exists?(config_path)

      st = OnboardingCommands.cancel(st)
      assert current_onboarding(st) == nil
      refute File.exists?(config_path)
    end

    test "Finish keeps comments-only and non-DSL config.exs valid across repeated :setup runs" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      initial = """
      # Hand-written config without use Minga.Config
      custom_width = 4
      Minga.Config.set(:tab_width, custom_width)
      """

      File.write!(config_path, initial)
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(16)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st) == nil
      after_first = File.read!(config_path)
      assert after_first =~ "# Hand-written config without use Minga.Config"
      assert after_first =~ "Minga.Config.set(:tab_width, custom_width)"
      assert after_first =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      assert after_first =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert after_first =~ "Elixir.Minga.Config.set(:font_size, 16)"

      st =
        OnboardingCommands.open(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:vim)
        |> OnboardingCommands.set_theme(:catppuccin_latte)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert current_onboarding(st) == nil
      after_second = File.read!(config_path)
      assert [_single] = Regex.scan(~r/# BEGIN minga onboarding/, after_second)
      assert [_single_end] = Regex.scan(~r/# END minga onboarding/, after_second)
      assert after_second =~ "Minga.Config.set(:tab_width, custom_width)"
      assert after_second =~ "Elixir.Minga.Config.set(:editing_model, :vim)"
      assert after_second =~ "Elixir.Minga.Config.set(:theme, :catppuccin_latte)"
      refute after_second =~ "Elixir.Minga.Config.set(:editing_model, :cua)"
      refute after_second =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
    end

    test "Finish reports an inline error and preserves bytes when config.exs is invalid UTF-8" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original = <<0x23, 0x20, 0xFF, 0xFE, 0x0A>>
      File.write!(config_path, original)

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "not valid UTF-8"
      assert File.read!(config_path) == original
    end

    test "Finish reports an inline error and preserves heredoc bytes when config.exs has a syntax error" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original = """
      doc = \"\"\"
      # BEGIN minga onboarding (managed by :setup)  
      keep this heredoc line intact
      \"\"\"

      broken = (

      # BEGIN minga onboarding (managed by :setup)
      set :theme, :old
      # END minga onboarding
      """

      File.write!(config_path, original)

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer, loader_server: nil, async?: false)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "syntax error"
      assert File.read!(config_path) == original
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

    test "surface_action_payload set_font_family correlates font_selection_seq through state and render model" do
      ctx = start_home_editor()
      st = open_setup(state(ctx), available_fonts: ["Menlo", "JetBrains Mono", "Fira Code"])

      st =
        GuiActionHandler.dispatch(
          st,
          {:surface_action_payload, 194, 1, "set_font_family", 0, 42, "Fira Code"}
        )

      onb = current_onboarding(st)
      assert onb.font_selection_seq == 42
      assert onb.font_family == "Fira Code"
      refute onb.custom_font_selected?
      assert OnboardingBuilder.build_model(onb, nil, :gtk4).font_selection_seq == 42

      st_custom =
        GuiActionHandler.dispatch(
          st,
          {:surface_action_payload, 194, 1, "set_font_family", 0, 43, ""}
        )

      onb_custom = current_onboarding(st_custom)
      assert onb_custom.font_selection_seq == 43
      assert onb_custom.custom_font_selected?

      # aux_id == 0 preserves the current font_selection_seq for unsequenced callers.
      st_unsequenced =
        GuiActionHandler.dispatch(
          st_custom,
          {:surface_action_payload, 194, 1, "set_font_family", 0, 0, "JetBrains Mono"}
        )

      onb_unsequenced = current_onboarding(st_unsequenced)
      assert onb_unsequenced.font_selection_seq == 43
      assert onb_unsequenced.font_family == "JetBrains Mono"
      refute onb_unsequenced.custom_font_selected?
    end
  end

  test "finishes onboarding, opens *home*, and sends the first prompt through a stand-in provider" do
    test_pid = self()
    dir = tmp_dir()
    config_path = Path.join(dir, "config.exs")
    gui_path = Path.join(dir, "gui_settings.exs")
    writer = start_supervised!({Writer, name: nil, path: gui_path})
    events = __MODULE__.HomeJourneyEvents
    start_supervised!({Minga.Events, name: events})
    opts = start_supervised!({Options, name: nil, events_registry: events})
    sessions = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    manager =
      start_supervised!({MingaAgent.SessionManager, name: nil, session_supervisor: sessions})

    {:ok, _} = Options.set(opts, :agent_provider, :auto)
    {:ok, _} = Options.set(opts, :agent_model, "openai:gpt-other")

    resolver_opts = [
      backend_spec: MingaAgent.ProviderPacks.Native.spec(),
      credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
      models: [
        native_test_model("gpt-other", "GPT Other"),
        native_test_model("gpt-native", "GPT Native")
      ],
      providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
    ]

    ctx =
      start_editor("",
        empty: true,
        project_root: dir,
        home: [place: :project, recents: [], git: nil],
        options_server: opts,
        events_registry: events,
        agent_session_manager: manager,
        agent_provider_module: MingaAgent.Providers.Native,
        agent_provider_opts: [
          credential_opts: [
            env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
            credentials_reader: fn _path -> {:ok, %{}} end
          ],
          model_resolver_opts: resolver_opts,
          config: %MingaAgent.Config{tool_approval: :none},
          max_retries: 0,
          llm_client: fn model, messages, _opts ->
            send(test_pid, {:first_prompt_received, model, messages})
            stream_text_reply("Welcome to Home")
          end
        ]
      )

    st =
      open_setup(state(ctx),
        origin: :first_run,
        config_path: config_path,
        gui_settings_path: gui_path,
        steps: Onboarding.enabled_steps(:macos),
        loader_server: nil,
        route_registry: nil,
        credential_opts: [config_dir: dir],
        oauth_path: Path.join(dir, "oauth.json"),
        probe_async?: false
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
    Minga.Test.Call.replace_state(ctx.editor, fn _old -> st end)

    send_gui_action_sync(ctx, {:surface_action, 192, 1, "pick_model", 0})

    picker_state =
      wait_until(ctx, &picker_has_gpt_native?/1, message: "GPT Native did not appear")

    {:picker, %{picker_ui: pui}} = picker_state.shell_runtime.state.modal

    {idx, _i, _item} =
      Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
        item.label == "GPT Native"
      end)

    send_gui_action_sync(ctx, {:picker_item_activate, pui.activation_offer.generation, idx})

    send_gui_action_sync(
      ctx,
      {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Hello from onboarding"}
    )

    send_gui_action_sync(ctx, {:surface_action, 192, 1, "composer_submit", 0})

    assert_receive {:first_prompt_received, %LLMDB.Model{provider_model_id: "gpt-native"},
                    messages}

    assert Enum.any?(messages, fn
             %ReqLLM.Message{role: :user, content: parts} ->
               Enum.any?(
                 parts,
                 &match?(
                   %ReqLLM.Message.ContentPart{type: :text, text: "Hello from onboarding"},
                   &1
                 )
               )

             _ ->
               false
           end)

    assert state(ctx).workspace.launchpad != nil
  end

  defp picker_has_gpt_native?(%{
         shell_runtime: %{
           state: %{modal: {:picker, %{picker_ui: %{activation_offer: %{items: items}}}}}
         }
       }) do
    Enum.any?(items, fn {_id, _idx, item} -> item.label == "GPT Native" end)
  end

  defp picker_has_gpt_native?(_state), do: false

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

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp start_home_editor do
    ctx = start_editor("")

    Minga.Test.Call.replace_state(ctx.editor, fn st ->
      ws = st.workspace
      %{st | workspace: %{ws | buffers: %{ws.buffers | active: nil, list: []}}}
    end)

    ctx
  end

  describe "two-step edit-scoped overlay clear (#6193)" do
    test "reopening two-step Setup and editing only font_size preserves saved theme in gui_settings.exs" do
      ctx = start_editor("")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")
      File.write!(gui_path, "use Minga.Config\nset :theme, :astrodark\n")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      st =
        OnboardingCommands.open(%{Minga.Test.Call.state(ctx.editor) | effect_scheduler: nil},
          origin: :setup,
          steps: [:keys, :appearance],
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_font_size(19)
        |> OnboardingCommands.finish(writer_server: writer)

      assert current_onboarding(st) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:font_size, 19)"
      assert File.read!(gui_path) =~ "set :theme, :astrodark"
    end

    test "retrying a failed two-step save routes through OnboardingSave and keeps native Quit protection active" do
      ctx = start_editor("")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")
      File.write!(gui_path, "use Minga.Config\nset :theme, :astrodark\n")

      # First finish fails because the passed writer path does not match gui_path.
      wrong_gui = Path.join(dir, "other_gui_settings.exs")
      wrong_writer = start_supervised!({Writer, name: nil, path: wrong_gui}, id: :wrong_writer)

      st_failed =
        OnboardingCommands.open(%{Minga.Test.Call.state(ctx.editor) | effect_scheduler: nil},
          origin: :setup,
          steps: [:keys, :appearance],
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_font_size(19)
        |> OnboardingCommands.finish(writer_server: wrong_writer)

      assert current_onboarding(st_failed).finish.phase == :failed
      assert current_onboarding(st_failed).finish.can_retry?
      refute current_onboarding(st_failed).config_saved?

      # Re-enable EffectScheduler and retry with a matching writer; native Quit guard stays active while saving.
      good_writer = start_supervised!({Writer, name: nil, path: gui_path}, id: :good_writer)

      sched_state = %{
        st_failed
        | effect_scheduler: Minga.Test.Call.state(ctx.editor).effect_scheduler
      }

      st_retrying = OnboardingCommands.retry_failed(sched_state, writer_server: good_writer)

      assert MingaEditor.State.Interaction.onboarding_save?(st_retrying.interaction)
      assert Onboarding.saving?(current_onboarding(st_retrying))
      assert current_onboarding(st_retrying).save_request_id != nil
    end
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
