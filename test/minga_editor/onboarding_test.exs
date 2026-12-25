defmodule MingaEditor.OnboardingTest do
  use Minga.Test.EditorCase, async: true

  import Bitwise, only: [band: 2]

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

      # Two consecutive relative increments from 13 pt (mixing menu zoom and stepper) save 15 pt on Finish.
      writer =
        start_supervised!(
          {Writer, name: nil, path: current_onboarding(st).gui_settings_path, debounce_ms: 10_000}
        )

      st = OnboardingCommands.set_font_size(st, 13)
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      st = GuiActionHandler.dispatch(st, {:font_size_adjust, :increase})
      assert current_onboarding(st).font_size == 15
      config_path = current_onboarding(st).config_path
      _st = OnboardingCommands.finish(%{st | effect_scheduler: nil}, writer_server: writer)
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
      base = sync_state(ctx)
      st = %{base | interaction: %{base.interaction | options_server: opts}}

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

      st = OnboardingCommands.finish(st, writer_server: writer)
      assert current_onboarding(st) == nil

      assert File.read!(config_path) =~
               ~s|Elixir.Minga.Config.set(:font_family, "DejaVu Sans Mono")|
    end

    test "first-run with pre-populated available_fonts and zero-font fallback both match preview and saved setting" do
      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil})
      base = sync_state(ctx)
      st = %{base | interaction: %{base.interaction | options_server: opts}}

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

      st_empty = OnboardingCommands.finish(st_empty, writer_server: empty_writer)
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
      base = sync_state(ctx)
      st = %{base | interaction: %{base.interaction | options_server: opts}}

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

      st = OnboardingCommands.finish(st, writer_server: writer)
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
      base = sync_state(ctx)
      st = %{base | interaction: %{base.interaction | options_server: opts}}

      st =
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_available_fonts(["Büro Mono", "Fira Code"])
        |> OnboardingCommands.set_font_family("")
        |> OnboardingCommands.set_custom_font_change("büro mono")
        |> OnboardingCommands.finish(writer_server: writer)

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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(15)
        |> OnboardingCommands.finish(writer_server: writer)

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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error != ""
      refute File.exists?(config_path)

      st = OnboardingCommands.cancel(st)
      assert current_onboarding(st) == nil
      refute File.exists?(config_path)
    end

    test "Finish preserves existing symlinks and restrictive permissions on config.exs and gui_settings.exs" do
      dir = tmp_dir()
      dotfiles = Path.join(dir, "dotfiles")
      xdg = Path.join(dir, "xdg")
      File.mkdir_p!(dotfiles)
      File.mkdir_p!(xdg)
      File.chmod!(dotfiles, 0o755)
      File.chmod!(xdg, 0o755)

      config_target = Path.join(dotfiles, "config.exs")
      config_link = Path.join(xdg, "config.exs")
      gui_target = Path.join(dotfiles, "gui_settings.exs")
      gui_link = Path.join(xdg, "gui_settings.exs")

      File.write!(config_target, "use Minga.Config\nbind :normal, \"SPC x\", :save\n")
      File.chmod!(config_target, 0o600)
      File.ln_s!("../dotfiles/config.exs", config_link)

      File.write!(
        gui_target,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      File.chmod!(gui_target, 0o640)
      File.ln_s!("../dotfiles/gui_settings.exs", gui_link)

      writer = start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_link,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert current_onboarding(st) == nil

      assert File.lstat!(config_link).type == :symlink
      assert File.read_link!(config_link) == "../dotfiles/config.exs"
      assert band(File.stat!(config_target).mode, 0o7777) == 0o600
      assert File.read!(config_target) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(config_target) =~ ~s(bind :normal, "SPC x", :save)

      assert File.lstat!(gui_link).type == :symlink
      assert File.read_link!(gui_link) == "../dotfiles/gui_settings.exs"
      assert band(File.stat!(gui_target).mode, 0o7777) == 0o640
      refute File.read!(gui_target) =~ "set :theme"
      assert File.read!(gui_target) =~ "set :wrap, true"
    end

    test "Finish keeps original config and GUI settings symlinks and permissions intact on failure" do
      dir = tmp_dir()
      dotfiles = Path.join(dir, "dotfiles")
      xdg = Path.join(dir, "xdg")
      File.mkdir_p!(dotfiles)
      File.mkdir_p!(xdg)
      File.chmod!(dotfiles, 0o755)
      File.chmod!(xdg, 0o755)

      config_target = Path.join(dotfiles, "config.exs")
      config_link = Path.join(xdg, "config.exs")
      gui_target = Path.join(dotfiles, "gui_settings.exs")
      gui_link = Path.join(xdg, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(config_target, original_config)
      File.chmod!(config_target, 0o600)
      File.ln_s!(config_target, config_link)
      config_target_inode = File.stat!(config_target).inode

      File.write!(gui_target, original_gui)
      File.chmod!(gui_target, 0o400)
      File.ln_s!(gui_target, gui_link)

      on_exit(fn -> File.chmod(gui_target, 0o644) end)

      writer = start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_link,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "permission denied"

      assert File.lstat!(config_link).type == :symlink
      assert File.read_link!(config_link) == config_target
      assert File.stat!(config_target).inode == config_target_inode
      assert band(File.stat!(config_target).mode, 0o7777) == 0o600
      assert File.read!(config_target) == original_config

      assert File.lstat!(gui_link).type == :symlink
      assert band(File.stat!(gui_target).mode, 0o7777) == 0o400
      assert File.read!(gui_target) == original_gui
    end

    test "Finish declines unreadable 0o200 gui_settings.exs before touching config.exs or discarding settings" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :wrap, true\n"

      File.write!(config_path, original_config)
      File.chmod!(config_path, 0o600)
      config_inode = File.stat!(config_path).inode

      File.write!(gui_path, original_gui)
      File.chmod!(gui_path, 0o200)
      on_exit(fn -> File.chmod(gui_path, 0o600) end)

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "permission denied"
      assert File.stat!(config_path).inode == config_inode
      assert band(File.stat!(config_path).mode, 0o7777) == 0o600
      assert File.read!(config_path) == original_config

      assert band(File.stat!(gui_path).mode, 0o7777) == 0o200
      File.chmod!(gui_path, 0o600)
      assert File.read!(gui_path) == original_gui
    end

    test "Finish preserves parenthesized set(:wrap, true) and declines unsupported hand-written gui_settings.exs" do
      dir = tmp_dir()
      ctx = start_editor("")

      # Valid parenthesized directive already in gui_settings.exs at Writer startup is preserved.
      config1 = Path.join(dir, "config1.exs")
      gui1 = Path.join(dir, "gui1.exs")
      File.write!(config1, "use Minga.Config\n")
      File.write!(gui1, "use Minga.Config\n\nset(:theme, :catppuccin_latte)\nset(:wrap, true)\n")
      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :p1)

      st1 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer1)

      assert current_onboarding(st1) == nil
      assert File.read!(config1) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(gui1) =~ "set :wrap, true"
      refute File.read!(gui1) =~ "set :theme"

      # Unsupported hand-written directive in gui_settings.exs is declined before touching config.exs.
      config2 = Path.join(dir, "config2.exs")
      gui2 = Path.join(dir, "gui2.exs")
      original_config2 = "use Minga.Config\nset :theme, :catppuccin_latte\n"

      original_gui2 =
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nbind :normal, \"SPC x\", :custom_cmd\n"

      File.write!(config2, original_config2)
      config2_inode = File.stat!(config2).inode
      File.write!(gui2, original_gui2)
      writer2 = start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :p2)

      st2 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer2)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "hand-written or unsupported"
      assert File.stat!(config2).inode == config2_inode
      assert File.read!(config2) == original_config2
      assert File.read!(gui2) == original_gui2
    end

    test "Finish preflights writer_server before touching config.exs when writer is stopped or path diverges" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      other_gui_path = Path.join(dir, "other_gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.chmod!(config_path, 0o600)
      original_inode = File.stat!(config_path).inode

      {:ok, stopped_writer} = Writer.start_link(name: nil, path: gui_path)
      ref = Process.monitor(stopped_writer)
      GenServer.stop(stopped_writer, :normal)
      assert_receive {:DOWN, ^ref, :process, ^stopped_writer, :normal}

      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: stopped_writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "settings writer process is not running"
      assert File.stat!(config_path).inode == original_inode
      assert band(File.stat!(config_path).mode, 0o7777) == 0o600
      assert File.read!(config_path) == original_config

      divergent_writer =
        start_supervised!({Writer, name: nil, path: other_gui_path, debounce_ms: 10_000})

      st2 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: divergent_writer)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "does not match wizard settings path"
      assert File.stat!(config_path).inode == original_inode
      assert band(File.stat!(config_path).mode, 0o7777) == 0o600
      assert File.read!(config_path) == original_config
    end

    test "Finish rejects shared resolved targets when gui_settings.exs links to config.exs" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_link = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nbind :normal, \"SPC x\", :keep\n"
      File.write!(config_path, original_config)
      File.ln_s!(config_path, gui_link)
      original_inode = File.stat!(config_path).inode

      writer = start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "same target file"
      assert File.stat!(config_path).inode == original_inode
      assert File.read!(config_path) == original_config
    end

    test "Finish declines unsupported hard-linked config.exs before modifying anything" do
      dir = tmp_dir()
      config_a = Path.join(dir, "dotfiles_config.exs")
      config_b = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(config_a, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.ln!(config_a, config_b)
      File.write!(gui_path, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      inode = File.stat!(config_a).inode

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_b,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "hard links"
      assert File.stat!(config_a).inode == inode
      assert File.stat!(config_b).inode == inode
      assert File.stat!(config_b).links == 2
      assert File.read!(gui_path) =~ "set :theme, :catppuccin_latte"
    end

    test "Finish waits for a definitive GUI settings write result before rolling back" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.chmod!(config_path, 0o600)

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}
      # Config write stays committed while waiting for the definitive clear_options outcome.
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      send(gated_writer, {:reply_clear, {:error, :eacces}})

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "permission denied"
      assert File.read!(config_path) == original_config
      assert band(File.stat!(config_path).mode, 0o7777) == 0o600
    end

    test "Finish preserves a newer external edit to config.exs instead of overwriting on rollback" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}

      newer_content =
        "use Minga.Config\n# external edit during save\nset :theme, :catppuccin_frappe\n"

      File.write!(config_path, newer_content)

      send(gated_writer, {:reply_clear, {:error, :eacces}})

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "modified externally"
      assert onb.save_error =~ "Recovery:"
      assert File.read!(config_path) == newer_content
    end

    test "Finish verifies settings commit on disk when writer exits after renaming gui_settings.exs" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\n")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}

      # Simulate writer exiting while the native commit participant finishes renaming on disk.
      send(
        gated_writer,
        {:crash_with_participant,
         fn ->
           File.write!(
             gui_path,
             "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"
           )

           :committed
         end}
      )

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert current_onboarding(st) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      refute File.read!(gui_path) =~ "set :theme"
    end

    test "Finish rolls back config.exs when writer exits before starting native commit or after confirmed abort" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      test_pid = self()
      ctx = start_editor("")

      # Case 1: Writer exits before starting NativeAtomicSave (no commit participant spawned).
      gated_writer_early = start_gated_writer(test_pid, gui_path)

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task1 =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer_early)
        end)

      assert_receive {:clear_options_called, ^gated_writer_early}
      send(gated_writer_early, :crash_without_reply)

      st1 = Task.await(task1, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb1 = current_onboarding(st1)
      assert onb1.save_error =~ "settings writer exited"
      assert File.read!(config_path) == original_config

      # Case 2: Writer exits after spawning NativeAtomicSave, and participant confirms pre-commit abort.
      gated_writer_abort = start_gated_writer(test_pid, gui_path)

      task2 =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer_abort)
        end)

      assert_receive {:clear_options_called, ^gated_writer_abort}
      send(gated_writer_abort, {:crash_with_participant, fn -> :aborted end})

      st2 = Task.await(task2, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "settings writer exited"
      assert File.read!(config_path) == original_config
    end

    test "Finish rolls back config.exs on :noproc even if gui_settings.exs was externally edited after preflight" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      writer_name = :"onboarding_noproc_writer_#{System.unique_integer([:positive])}"
      {:ok, _writer} = Writer.start_link(name: writer_name, path: gui_path, debounce_ms: 10_000)

      external_gui = "use Minga.Config\n\nset :tab_width, 4\n"
      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer_name,
          config_write_opts: [
            before_commit: fn ->
              :ok = GenServer.stop(writer_name, :normal)
              File.write!(gui_path, external_gui)
            end
          ]
        )

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "settings writer process is not running"
      assert File.read!(config_path) == original_config
      assert File.read!(gui_path) == external_gui
    end

    test "Finish reconciles unconfirmed rollback rename when original config.exs snapshot is restored" do
      dir = tmp_dir()
      ctx = start_editor("")
      test_pid = self()

      # Case 1: Rollback helper atomically restores the symlinked 0o600 config.exs and loses ack.
      dotfiles1 = Path.join(dir, "dotfiles1")
      xdg1 = Path.join(dir, "xdg1")
      File.mkdir_p!(dotfiles1)
      File.mkdir_p!(xdg1)
      File.chmod!(dotfiles1, 0o755)
      File.chmod!(xdg1, 0o755)
      target1 = Path.join(dotfiles1, "config.exs")
      config1 = Path.join(xdg1, "config.exs")
      gui1 = Path.join(xdg1, "gui_settings.exs")
      original1 = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(target1, original1)
      File.chmod!(target1, 0o600)
      File.ln_s!("../dotfiles1/config.exs", config1)
      File.write!(gui1, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")

      gated1 = start_gated_writer(test_pid, gui1)

      init1 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task1 =
        Task.async(fn ->
          OnboardingCommands.finish(init1,
            writer_server: gated1,
            config_write_opts: [
              restore_fn: fn target_info, bytes, stat, opts ->
                {observer, other_opts} = Keyword.pop(opts, :commit_observer)
                :ok = Writer.write_target_preserving(target_info, bytes, stat, other_opts)

                spawn_simulated_participant(observer, fn ->
                  {:unconfirmed, :helper_terminated}
                end)

                {:error, :write_outcome_unconfirmed}
              end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated1}
      send(gated1, {:reply_clear, {:error, :eacces}})

      st1 = Task.await(task1, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb1 = current_onboarding(st1)
      assert onb1.save_error =~ "permission denied"
      refute onb1.save_error =~ "rollback"
      refute onb1.save_error =~ "revert"
      assert File.lstat!(config1).type == :symlink
      assert band(File.stat!(target1).mode, 0o7777) == 0o600
      assert File.read!(target1) == original1

      # Case 2: Rollback helper terminates before restoring (receipt bytes remain) -> definite rollback failure.
      config2 = Path.join(dir, "config2.exs")
      gui2 = Path.join(dir, "gui2.exs")
      File.write!(config2, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui2, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated2 = start_gated_writer(test_pid, gui2)

      init2 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task2 =
        Task.async(fn ->
          OnboardingCommands.finish(init2,
            writer_server: gated2,
            config_write_opts: [
              restore_fn: fn _target_info, _bytes, _stat, opts ->
                spawn_simulated_participant(
                  Keyword.get(opts, :commit_observer),
                  fn -> {:unconfirmed, :helper_terminated} end
                )

                {:error, :write_outcome_unconfirmed}
              end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated2}
      send(gated2, {:reply_clear, {:error, :eacces}})

      st2 = Task.await(task2, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "rollback of"
      assert onb2.save_error =~ "failed"
      assert onb2.save_error =~ "Recovery:"
      assert File.read!(config2) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      # Case 3: Rollback commit worker lost with unverified disk state -> explicit unconfirmed recovery banner.
      config3 = Path.join(dir, "config3.exs")
      gui3 = Path.join(dir, "gui3.exs")
      File.write!(config3, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui3, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated3 = start_gated_writer(test_pid, gui3)

      init3 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config3,
          gui_settings_path: gui3
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task3 =
        Task.async(fn ->
          OnboardingCommands.finish(init3,
            writer_server: gated3,
            config_write_opts: [
              restore_fn: fn _target_info, _bytes, _stat, opts ->
                spawn_simulated_participant(
                  Keyword.get(opts, :commit_observer),
                  fn -> {:unconfirmed, :worker_lost} end
                )

                {:error, :write_outcome_unconfirmed}
              end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated3}
      send(gated3, {:reply_clear, {:error, :eacces}})

      st3 = Task.await(task3, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb3 = current_onboarding(st3)
      assert onb3.save_error =~ "rollback status of"
      assert onb3.save_error =~ "could not be confirmed"
      assert onb3.save_error =~ "Recovery:"
      refute onb3.save_error =~ "failed ("

      # Case 4: Repeat Setup writes byte-identical managed block and rollback helper stops before restoring.
      config4 = Path.join(dir, "config4.exs")
      gui4 = Path.join(dir, "gui4.exs")

      repeat_draft_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config4,
          gui_settings_path: gui4
        )

      identical_bytes =
        OnboardingWriter.generate_fresh(
          Onboarding.draft_options(current_onboarding(repeat_draft_state))
        )

      File.write!(config4, identical_bytes)
      File.chmod!(config4, 0o600)
      File.write!(gui4, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated4 = start_gated_writer(test_pid, gui4)

      task4 =
        Task.async(fn ->
          OnboardingCommands.finish(repeat_draft_state,
            writer_server: gated4,
            config_write_opts: [
              restore_fn: fn _target_info, _bytes, _stat, opts ->
                spawn_simulated_participant(
                  Keyword.get(opts, :commit_observer),
                  fn -> {:unconfirmed, :helper_terminated} end
                )

                {:error, :write_outcome_unconfirmed}
              end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated4}
      send(gated4, {:reply_clear, {:error, :eacces}})

      st4 = Task.await(task4, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb4 = current_onboarding(st4)
      assert onb4.save_error =~ "permission denied"
      refute onb4.save_error =~ "rollback"
      refute onb4.save_error =~ "Recovery:"
      assert File.read!(config4) == identical_bytes
      assert band(File.stat!(config4).mode, 0o7777) == 0o600

      # Case 5: Repeat Setup writes byte-identical managed block and rollback staging returns {:error, :enospc}.
      config5_target = Path.join(dir, "config5_target.exs")
      config5_link = Path.join(dir, "config5.exs")
      gui5 = Path.join(dir, "gui5.exs")

      File.write!(config5_target, identical_bytes)
      File.chmod!(config5_target, 0o600)
      File.ln_s!(config5_target, config5_link)
      File.write!(gui5, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")

      repeat_staging_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config5_link,
          gui_settings_path: gui5
        )

      gated5 = start_gated_writer(test_pid, gui5)

      task5 =
        Task.async(fn ->
          OnboardingCommands.finish(repeat_staging_state,
            writer_server: gated5,
            config_write_opts: [
              restore_fn: fn _target_info, _bytes, _stat, _opts ->
                {:error, :enospc}
              end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated5}
      send(gated5, {:reply_clear, {:error, :eacces}})

      st5 = Task.await(task5, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb5 = current_onboarding(st5)
      assert onb5.save_error =~ "permission denied"
      refute onb5.save_error =~ "rollback"
      refute onb5.save_error =~ "Recovery:"
      assert File.lstat!(config5_link).type == :symlink
      assert File.read_link!(config5_link) == config5_target
      assert File.read!(config5_target) == identical_bytes
      assert band(File.stat!(config5_target).mode, 0o7777) == 0o600

      # Case 6: Missing config.exs created by Finish is edited externally before rollback (conflict),
      # preserving the newer user changes and giving non-destructive recovery advice.
      config6 = Path.join(dir, "config6.exs")
      gui6 = Path.join(dir, "gui6.exs")
      File.write!(gui6, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated6 = start_gated_writer(test_pid, gui6)

      missing_conflict_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config6,
          gui_settings_path: gui6
        )

      task6 =
        Task.async(fn ->
          OnboardingCommands.finish(missing_conflict_state, writer_server: gated6)
        end)

      assert_receive {:clear_options_called, ^gated6}
      newer_user_config = "use Minga.Config\nset :tab_width, 8\n"
      File.write!(config6, newer_user_config)
      send(gated6, {:reply_clear, {:error, :eacces}})

      st6 = Task.await(task6, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb6 = current_onboarding(st6)
      assert onb6.save_error =~ "newer changes that were preserved"
      assert onb6.save_error =~ "Recovery:"
      refute onb6.save_error =~ "remove"
      assert File.read!(config6) == newer_user_config

      # Case 7: Symlinked gui_settings.exs is retargeted to another file with matching cleared bytes
      # before an unconfirmed clear resolves; OnboardingSave refuses false success.
      config7 = Path.join(dir, "config7.exs")
      gui7_target_a = Path.join(dir, "gui7_target_a.exs")
      gui7_target_b = Path.join(dir, "gui7_target_b.exs")
      gui7_link = Path.join(dir, "gui7_link.exs")
      original_config7 = "use Minga.Config\nset :theme, :catppuccin_latte\n"

      original_gui7 =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      cleared_gui7 =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"

      File.write!(config7, original_config7)
      File.write!(gui7_target_a, original_gui7)
      File.chmod!(gui7_target_a, 0o600)
      File.write!(gui7_target_b, cleared_gui7)
      File.chmod!(gui7_target_b, 0o600)
      File.ln_s!(gui7_target_a, gui7_link)

      gated7 = start_gated_writer(test_pid, gui7_link)

      retarget_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config7,
          gui_settings_path: gui7_link
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task7 =
        Task.async(fn ->
          OnboardingCommands.finish(retarget_state, writer_server: gated7)
        end)

      assert_receive {:clear_options_called, ^gated7}
      File.rm!(gui7_link)
      File.ln_s!(gui7_target_b, gui7_link)
      send(gated7, {:reply_clear, {:error, :write_outcome_unconfirmed}})

      st7 = Task.await(task7, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb7 = current_onboarding(st7)
      assert onb7.save_error =~ "could not confirm"
      assert File.read!(config7) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(gui7_target_a) == original_gui7

      # Case 8: Missing config.exs created by Finish is replaced by a newer read-only file before rollback;
      # stopped rollback fails inspection with :eacces, stays :ambiguous, and does not advise removal.
      config8 = Path.join(dir, "config8.exs")
      gui8 = Path.join(dir, "gui8.exs")
      File.write!(gui8, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated8 = start_gated_writer(test_pid, gui8)
      on_exit(fn -> File.chmod(config8, 0o644) end)

      ro_replace_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config8,
          gui_settings_path: gui8
        )

      task8 =
        Task.async(fn ->
          OnboardingCommands.finish(ro_replace_state, writer_server: gated8)
        end)

      assert_receive {:clear_options_called, ^gated8}
      newer_ro_config = "use Minga.Config\nset :tab_width, 12\n"
      File.write!(config8, newer_ro_config)
      File.chmod!(config8, 0o444)
      send(gated8, {:reply_clear, {:error, :eacces}})

      st8 = Task.await(task8, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb8 = current_onboarding(st8)
      assert onb8.save_error =~ "without verifying its contents"
      assert onb8.save_error =~ "Recovery: inspect"
      refute onb8.save_error =~ "remove"
      assert File.read!(config8) == newer_ro_config
      assert band(File.stat!(config8).mode, 0o7777) == 0o444

      # Case 9: Real Writer clear verifies config.exs receipt at before_commit authorization AND
      # conditionally restores original config target / gui_settings.exs when the pair diverges.
      config9_target_a = Path.join(dir, "config9_a.exs")
      config9_target_b = Path.join(dir, "config9_b.exs")
      config9_link = Path.join(dir, "config9.exs")
      gui9 = Path.join(dir, "gui9.exs")
      original_config9_a = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config9_target_a, original_config9_a)
      stale_b = "use Minga.Config\nset :theme, :catppuccin_frappe\n"
      File.write!(config9_target_b, stale_b)
      File.ln_s!(config9_target_a, config9_link)
      original_gui9 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui9, original_gui9)

      real_writer9 =
        start_supervised!({Writer, name: nil, path: gui9, debounce_ms: 10_000}, id: :w9)

      # 9a: config9_link retargeted before GUI clear runs -> before_commit refuses without stripping gui9,
      # and conditionally reverts config9_target_a while keeping config9_link -> config9_target_b untouched.
      proxy9a =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer9,
            fn ->
              File.rm!(config9_link)
              File.ln_s!(config9_target_b, config9_link)
            end,
            fn -> :ok end
          )
        end)

      st9a =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config9_link,
          gui_settings_path: gui9
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy9a)

      assert %Onboarding{} = onb9a = current_onboarding(st9a)
      assert onb9a.save_error =~ "restored original target"
      assert onb9a.save_error =~ config9_target_a
      assert onb9a.save_error =~ "Recovery:"
      assert File.lstat!(config9_link).type == :symlink
      assert File.read_link!(config9_link) == config9_target_b
      assert File.read!(config9_target_b) == stale_b
      assert File.read!(config9_target_a) == original_config9_a
      assert File.read!(gui9) == original_gui9

      # 9b: config9_link retargeted before GUI clear AND config9_target_a also edited concurrently ->
      # preserves config9_target_a's newer edit and names config9_target_a in Recovery.
      File.rm!(config9_link)
      File.ln_s!(config9_target_a, config9_link)
      newer_config9_a = "use Minga.Config\nset :tab_width, 10\n"

      proxy9b_conflict =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer9,
            fn ->
              File.write!(config9_target_a, newer_config9_a)
              File.rm!(config9_link)
              File.ln_s!(config9_target_b, config9_link)
            end,
            fn -> :ok end
          )
        end)

      st9b_conflict =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config9_link,
          gui_settings_path: gui9
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy9b_conflict)

      assert %Onboarding{} = onb9b_c = current_onboarding(st9b_conflict)
      assert onb9b_c.save_error =~ config9_target_a
      assert onb9b_c.save_error =~ "newer changes that were preserved"
      assert onb9b_c.save_error =~ "Recovery:"
      assert File.read!(config9_target_a) == newer_config9_a
      assert File.read!(config9_target_b) == stale_b
      assert File.read!(gui9) == original_gui9

      # 9c: config9_link retargeted after real clear -> symmetrically restores config9_target_a and gui9.
      File.write!(config9_target_a, original_config9_a)
      File.rm!(config9_link)
      File.ln_s!(config9_target_a, config9_link)

      proxy9b =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer9,
            fn -> :ok end,
            fn ->
              File.rm!(config9_link)
              File.ln_s!(config9_target_b, config9_link)
            end
          )
        end)

      st9b =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config9_link,
          gui_settings_path: gui9
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy9b)

      assert %Onboarding{} = onb9b = current_onboarding(st9b)
      assert onb9b.save_error =~ "restored"
      assert onb9b.save_error =~ config9_target_a
      assert onb9b.save_error =~ "Recovery:"
      assert File.read!(config9_target_a) == original_config9_a
      assert File.read!(gui9) == original_gui9
      assert File.read!(config9_target_b) == stale_b
      assert :ok = Writer.persist(real_writer9, :tab_width, 4)
      assert :ok = Writer.flush(real_writer9)
      assert File.read!(gui9) =~ "set :theme, :catppuccin_latte"
      assert File.read!(gui9) =~ "set :tab_width, 4"

      # 9d: newer external edit on gui9 after clear is preserved while config9_target_a is still restored cleanly.
      File.write!(gui9, original_gui9)
      File.rm!(config9_link)
      File.ln_s!(config9_target_a, config9_link)

      real_writer9c =
        start_supervised!({Writer, name: nil, path: gui9, debounce_ms: 10_000}, id: :w9c)

      newer_gui9 = "use Minga.Config\n\nset :tab_width, 6\nset :wrap, true\n"

      proxy9c =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer9c,
            fn -> :ok end,
            fn ->
              File.write!(gui9, newer_gui9)
              File.rm!(config9_link)
              File.ln_s!(config9_target_b, config9_link)
            end
          )
        end)

      st9c =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config9_link,
          gui_settings_path: gui9
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy9c)

      assert %Onboarding{} = onb9c = current_onboarding(st9c)
      assert onb9c.save_error =~ "changed before setup finished"
      assert onb9c.save_error =~ "restored"
      assert onb9c.save_error =~ "kept newer changes"
      assert onb9c.save_error =~ "Recovery: inspect"
      assert File.read!(config9_target_a) == original_config9_a
      assert File.read!(gui9) == newer_gui9

      # Case 10: Writer exits with :committed native participant while config.exs changed post-authorization;
      # resolve_participant_status(:committed, ...) routes through verify_committed_pair and restores gui10.
      config10 = Path.join(dir, "config10.exs")
      gui10 = Path.join(dir, "gui10.exs")
      File.write!(config10, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      original_gui10 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui10, original_gui10)

      real_writer10 =
        start_supervised!({Writer, name: nil, path: gui10, debounce_ms: 10_000}, id: :w10)

      newer_config10 = "use Minga.Config\nset :tab_width, 10\n"

      proxy10 =
        spawn(fn ->
          proxy_crash_committed_clear_loop(real_writer10, fn ->
            File.write!(config10, newer_config10)
          end)
        end)

      st10 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config10,
          gui_settings_path: gui10
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy10)

      assert %Onboarding{} = onb10 = current_onboarding(st10)
      assert onb10.save_error =~ "restored"
      assert onb10.save_error =~ "Recovery:"
      assert File.read!(gui10) == original_gui10
      assert File.read!(config10) == newer_config10

      # Case 11: GUI symlink retargeted after clear -> restores both config11 and gui11_a, preserving gui11_b.
      config11 = Path.join(dir, "config11.exs")
      gui11_a = Path.join(dir, "gui11_a.exs")
      gui11_b = Path.join(dir, "gui11_b.exs")
      gui11_link = Path.join(dir, "gui11.exs")
      original_config11 = "use Minga.Config\nset :theme, :catppuccin_latte\n"

      old_gui_with_override =
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(config11, original_config11)
      File.write!(gui11_a, old_gui_with_override)
      File.write!(gui11_b, old_gui_with_override)
      File.chmod!(gui11_a, 0o600)
      File.chmod!(gui11_b, 0o600)
      File.ln_s!(gui11_a, gui11_link)

      real_writer11 =
        start_supervised!({Writer, name: nil, path: gui11_link, debounce_ms: 10_000}, id: :w11)

      proxy11 =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer11,
            fn -> :ok end,
            fn ->
              File.rm!(gui11_link)
              File.ln_s!(gui11_b, gui11_link)
            end
          )
        end)

      st11 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config11,
          gui_settings_path: gui11_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy11)

      assert %Onboarding{} = onb11 = current_onboarding(st11)
      assert onb11.save_error =~ "target changed during write"
      assert onb11.save_error =~ "restored"
      assert File.read!(config11) == original_config11
      assert File.read!(gui11_a) == old_gui_with_override
      assert File.read!(gui11_b) == old_gui_with_override

      # Writer exit with :committed participant after GUI symlink retargeting also restores both config11 and gui11_a.
      File.write!(gui11_a, old_gui_with_override)
      File.rm!(gui11_link)
      File.ln_s!(gui11_a, gui11_link)

      real_writer11_exit =
        start_supervised!({Writer, name: nil, path: gui11_link, debounce_ms: 10_000},
          id: :w11_exit
        )

      proxy11_exit =
        spawn(fn ->
          proxy_crash_committed_clear_loop(real_writer11_exit, fn ->
            File.rm!(gui11_link)
            File.ln_s!(gui11_b, gui11_link)
          end)
        end)

      st11_exit =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config11,
          gui_settings_path: gui11_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy11_exit)

      assert %Onboarding{} = onb11_exit = current_onboarding(st11_exit)
      assert onb11_exit.save_error =~ "target changed during write"
      assert onb11_exit.save_error =~ "restored"
      assert File.read!(config11) == original_config11
      assert File.read!(gui11_a) == old_gui_with_override
      assert File.read!(gui11_b) == old_gui_with_override

      # Case 12: Both symlinks retargeted after clear -> restores config12_a and gui12_a, preserving *_b.
      config12_a = Path.join(dir, "config12_a.exs")
      config12_b = Path.join(dir, "config12_b.exs")
      config12_link = Path.join(dir, "config12.exs")
      gui12_a = Path.join(dir, "gui12_a.exs")
      gui12_b = Path.join(dir, "gui12_b.exs")
      gui12_link = Path.join(dir, "gui12.exs")

      File.write!(config12_a, original_config11)
      File.write!(config12_b, stale_b)
      File.chmod!(config12_a, 0o600)
      File.chmod!(config12_b, 0o600)
      File.ln_s!(config12_a, config12_link)

      File.write!(gui12_a, old_gui_with_override)
      File.write!(gui12_b, old_gui_with_override)
      File.chmod!(gui12_a, 0o600)
      File.chmod!(gui12_b, 0o600)
      File.ln_s!(gui12_a, gui12_link)

      real_writer12 =
        start_supervised!({Writer, name: nil, path: gui12_link, debounce_ms: 10_000}, id: :w12)

      proxy12 =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            real_writer12,
            fn -> :ok end,
            fn ->
              File.rm!(config12_link)
              File.ln_s!(config12_b, config12_link)
              File.rm!(gui12_link)
              File.ln_s!(gui12_b, gui12_link)
            end
          )
        end)

      st12 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config12_link,
          gui_settings_path: gui12_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy12)

      assert %Onboarding{} = onb12 = current_onboarding(st12)
      assert onb12.save_error =~ "target changed during write"
      assert onb12.save_error =~ "restored"
      assert onb12.save_error =~ config12_a
      assert onb12.save_error =~ gui12_a
      assert onb12.save_error =~ "Recovery: inspect"
      assert File.read!(config12_a) == original_config11
      assert File.read!(gui12_a) == old_gui_with_override
      assert File.read!(config12_b) == stale_b
      assert File.read!(gui12_b) == old_gui_with_override
    end

    test "Finish treats writer exit with lost commit worker as explicit uncertain outcome" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      original_gui =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(gui_path, original_gui)

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}

      # Worker dies while helper may still be committing and disk isn't confirmed.
      send(
        gated_writer,
        {:crash_with_participant, fn -> {:unconfirmed, :worker_lost} end}
      )

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "could not confirm"
      assert onb.save_error =~ "Recovery:"
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
    end

    test "Finish rejects identical-bytes external gui_settings.exs replacement on :worker_lost and preserves Writer clear_receipt across exit" do
      dir = tmp_dir()
      ctx = start_editor("")

      # Subcase A: External identical-copy replacement on :worker_lost fails staged_identity verification ->
      # stays :ambiguous instead of claiming ownership or falsely reporting success.
      config_a = Path.join(dir, "config_a.exs")
      gui_a = Path.join(dir, "gui_a.exs")
      File.write!(config_a, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      File.write!(
        gui_a,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      File.chmod!(gui_a, 0o600)

      real_writer_a =
        start_supervised!({Writer, name: nil, path: gui_a, debounce_ms: 10_000}, id: :w_id_a)

      external_cleared =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"

      proxy_a =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
              GenServer.reply(from, Writer.preflight_clear(real_writer_a, names, expected_path))

              receive do
                {:"$gen_call", from2, {:clear_options, _names, opts}} ->
                  expected_target = Keyword.fetch!(opts, :expected_target)
                  expected_stamp = Keyword.fetch!(opts, :expected_stamp)
                  expected_hash = Keyword.fetch!(opts, :expected_content_hash)

                  :ok =
                    Writer.write_target_preserving(
                      expected_target,
                      external_cleared,
                      nil,
                      expected_stamp: expected_stamp,
                      expected_content_hash: expected_hash
                    )

                  # Emit an unmatching staged_identity (as from an aborted or different native stage)
                  if match?({_pid, _token}, Keyword.get(opts, :commit_observer)) do
                    {caller_pid, caller_token} = Keyword.get(opts, :commit_observer)

                    send(
                      caller_pid,
                      {:staged_identity, caller_token, {0, 0, 999_999_999, :regular}}
                    )
                  end

                  spawn_simulated_participant(
                    Keyword.get(opts, :commit_observer),
                    fn -> {:unconfirmed, :worker_lost} end
                  )

                  GenServer.reply(from2, {:error, :write_outcome_unconfirmed})
              end
          end
        end)

      st_a =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_a,
          gui_settings_path: gui_a
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_a)

      assert %Onboarding{} = onb_a = current_onboarding(st_a)
      assert onb_a.save_error =~ "could not confirm"
      assert File.read!(gui_a) == external_cleared
      assert File.read!(config_a) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"

      # Subcase B: Writer emits :clear_receipt before exiting on retargeted GUI symlink;
      # OnboardingSave preserves clear_receipt across exit and symmetrically restores original target.
      config_b = Path.join(dir, "config_b.exs")
      gui_b_target1 = Path.join(dir, "gui_b_1.exs")
      gui_b_target2 = Path.join(dir, "gui_b_2.exs")
      gui_b_link = Path.join(dir, "gui_b.exs")
      original_config_b = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui_b = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(config_b, original_config_b)
      File.write!(gui_b_target1, original_gui_b)
      File.write!(gui_b_target2, original_gui_b)
      File.chmod!(gui_b_target1, 0o600)
      File.chmod!(gui_b_target2, 0o600)
      File.ln_s!(gui_b_target1, gui_b_link)

      real_writer_b =
        start_supervised!({Writer, name: nil, path: gui_b_link, debounce_ms: 10_000}, id: :w_id_b)

      proxy_b =
        spawn(fn ->
          proxy_crash_committed_clear_loop(
            real_writer_b,
            fn ->
              File.rm!(gui_b_link)
              File.ln_s!(gui_b_target2, gui_b_link)
            end,
            true
          )
        end)

      st_b =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_b,
          gui_settings_path: gui_b_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_b)

      assert %Onboarding{} = onb_b = current_onboarding(st_b)
      assert onb_b.save_error =~ "restored"
      assert onb_b.save_error =~ gui_b_target1
      assert File.read!(config_b) == original_config_b
      assert File.read!(gui_b_target1) == original_gui_b
      assert File.read!(gui_b_target2) == original_gui_b
    end

    test "Finish restores config.exs when native helper terminates without commit receipt and gui_settings.exs is unchanged" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)

      original_gui =
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      File.write!(gui_path, original_gui)

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}

      # Native helper exited without a receipt while gui_settings.exs stayed at its preflight revision.
      send(
        gated_writer,
        {:reply_with_participant, fn -> {:unconfirmed, :helper_terminated} end,
         {:error, :write_outcome_unconfirmed}}
      )

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "write outcome could not be confirmed"
      assert File.read!(config_path) == original_config
      assert File.read!(gui_path) == original_gui
    end

    test "Finish refuses in-place gui_settings.exs edit after preflight and rolls back config.exs while preserving the edit" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)

      initial_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(gui_path, initial_gui)
      gui_inode = File.stat!(gui_path).inode

      real_writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      edited_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      proxy_writer =
        spawn_link(fn ->
          proxy_inplace_edit_writer_loop(real_writer, gui_path, edited_gui)
        end)

      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "target changed during write"
      assert File.read!(config_path) == original_config
      assert File.stat!(gui_path).inode == gui_inode
      assert File.read!(gui_path) == edited_gui
    end

    test "Finish refuses before touching config.exs and preserves an unrelated gui_settings.exs edit made before preflight" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.chmod!(config_path, 0o600)
      config_inode = File.stat!(config_path).inode

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 2\n"
      )

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      edited_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :tab_width, 4\n"
      File.write!(gui_path, edited_gui)

      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "target changed during write"
      assert File.stat!(config_path).inode == config_inode
      assert File.read!(config_path) == original_config
      assert File.read!(gui_path) == edited_gui

      # Pending queued Settings write + external edit refuses Finish cleanly and rebases the queued edit
      # onto the external edit on flush without reverting :tab_width back to 2.
      assert :ok = Writer.persist(writer, :wrap, true)
      assert Writer.pending?(writer)

      st_queued =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb_queued = current_onboarding(st_queued)
      assert onb_queued.save_error =~ "target changed during write"
      assert File.stat!(config_path).inode == config_inode
      assert File.read!(config_path) == original_config

      send(writer, :flush)
      Minga.Test.Call.state(writer)
      flushed_gui = File.read!(gui_path)
      assert flushed_gui =~ "set :tab_width, 4"
      assert flushed_gui =~ "set :wrap, true"
      refute flushed_gui =~ "set :tab_width, 2"
    end

    test "subsequent Settings save after recovered Finish keeps cleared onboarding overrides cleared" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      real_writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      proxy_writer =
        spawn_link(fn ->
          proxy_unconfirmed_committed_clear_loop(real_writer)
        end)

      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_writer)

      assert current_onboarding(st) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      refute File.read!(gui_path) =~ "set :theme"

      # A subsequent unrelated Settings write must NOT restore the cleared :theme override.
      assert :ok = Writer.persist(real_writer, :tab_width, 4)
      assert :ok = Writer.flush(real_writer)

      final_gui = File.read!(gui_path)
      assert final_gui =~ "set :tab_width, 4"
      assert final_gui =~ "set :wrap, true"
      refute final_gui =~ "set :theme"
    end

    test "recovered Finish keeps and flushes a Settings edit queued before reconciliation" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      File.write!(
        gui_path,
        "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      )

      real_writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      proxy_writer =
        spawn_link(fn ->
          proxy_unconfirmed_committed_clear_loop(real_writer, fn ->
            # Queue an unrelated Settings edit while Finish is clearing and before reconciliation runs.
            assert :ok = Writer.persist(real_writer, :tab_width, 4)
          end)
        end)

      ctx = start_editor("")

      st =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_writer)

      assert current_onboarding(st) == nil
      assert Writer.pending?(real_writer)

      assert :ok = Writer.flush(real_writer)
      final_gui = File.read!(gui_path)
      assert final_gui =~ "set :tab_width, 4"
      assert final_gui =~ "set :wrap, true"
      refute final_gui =~ "set :theme"
    end

    test "Finish reconciles config.exs helper failure after replacement and preserves unrelated concurrent changes" do
      dir = tmp_dir()
      ctx = start_editor("")

      # Subcase 1: helper fails unconfirmed (:helper_terminated) after replacing config.exs with intended bytes.
      config1 = Path.join(dir, "config1.exs")
      gui1 = Path.join(dir, "gui1.exs")
      File.write!(config1, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui1, "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n")
      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w1)

      st1 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer1,
          config_write_opts: [
            write_fn: fn target_info, bytes, stat, opts ->
              {observer, other_opts} = Keyword.pop(opts, :commit_observer)
              :ok = Writer.write_target_preserving(target_info, bytes, stat, other_opts)

              spawn_simulated_participant(observer, fn ->
                {:unconfirmed, :helper_terminated}
              end)

              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert current_onboarding(st1) == nil
      assert File.read!(config1) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      refute File.read!(gui1) =~ "set :theme"
      assert File.read!(gui1) =~ "set :wrap, true"

      # Subcase 2: helper fails after replacing config.exs AND an unrelated concurrent edit lands before reconciliation.
      config2 = Path.join(dir, "config2.exs")
      gui2 = Path.join(dir, "gui2.exs")
      File.write!(config2, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      original_gui2 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(gui2, original_gui2)
      writer2 = start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w2)

      concurrent_edit =
        "use Minga.Config\n# concurrent unrelated change\nset :tab_width, 6\nset :theme, :astrodark\n"

      st2 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer2,
          config_write_opts: [
            write_fn: fn target_info, bytes, stat, opts ->
              {observer, other_opts} = Keyword.pop(opts, :commit_observer)
              :ok = Writer.write_target_preserving(target_info, bytes, stat, other_opts)
              File.write!(config2, concurrent_edit)

              spawn_simulated_participant(observer, fn ->
                {:unconfirmed, :helper_terminated}
              end)

              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "Could not confirm"
      assert onb2.save_error =~ "Recovery:"
      assert File.read!(config2) == concurrent_edit
      assert File.read!(gui2) == original_gui2

      # Subcase 3: post-write stamp_fn fails after commit, and follow-up gui_settings failure still rolls back safely.
      config3 = Path.join(dir, "config3.exs")
      gui3 = Path.join(dir, "gui3.exs")
      original_config3 = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config3, original_config3)
      File.write!(gui3, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      test_pid = self()
      gated_writer3 = start_gated_writer(test_pid, gui3)

      # Reconcile when post-write stamp lookup fails transiently while config3 stays committed,
      # then verify rollback still succeeds if gui_settings clear returns :eacces.
      initial3 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config3,
          gui_settings_path: gui3
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task3 =
        Task.async(fn ->
          OnboardingCommands.finish(initial3,
            writer_server: gated_writer3,
            config_write_opts: [stamp_fn: fn _target -> {:error, :eacces} end]
          )
        end)

      assert_receive {:clear_options_called, ^gated_writer3}
      assert File.read!(config3) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      send(gated_writer3, {:reply_clear, {:error, :eacces}})

      st3 = Task.await(task3, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb3 = current_onboarding(st3)
      assert onb3.save_error =~ "permission denied"
      assert File.read!(config3) == original_config3

      # Subcase 4: worker lost while disk is unchanged stays explicit :ambiguous vs :helper_terminated.
      config4 = Path.join(dir, "config4.exs")
      gui4 = Path.join(dir, "gui4.exs")
      original_config4 = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config4, original_config4)
      File.write!(gui4, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      writer4 = start_supervised!({Writer, name: nil, path: gui4, debounce_ms: 10_000}, id: :w4)

      st4_worker_lost =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config4,
          gui_settings_path: gui4
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer4,
          config_write_opts: [
            write_fn: fn _target_info, _bytes, _stat, opts ->
              observer = Keyword.get(opts, :commit_observer)
              spawn_simulated_participant(observer, fn -> {:unconfirmed, :worker_lost} end)
              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert %Onboarding{} = onb4a = current_onboarding(st4_worker_lost)
      assert onb4a.save_error =~ "Recovery:"
      assert File.read!(config4) == original_config4
      assert File.read!(gui4) =~ "set :theme, :catppuccin_latte"

      st4_helper_exit =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config4,
          gui_settings_path: gui4
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer4,
          config_write_opts: [
            write_fn: fn _target_info, _bytes, _stat, opts ->
              observer = Keyword.get(opts, :commit_observer)

              spawn_simulated_participant(observer, fn ->
                {:unconfirmed, :helper_terminated}
              end)

              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert %Onboarding{} = onb4b = current_onboarding(st4_helper_exit)
      assert onb4b.save_error =~ "write outcome could not be confirmed"
      refute onb4b.save_error =~ "Recovery:"
      assert File.read!(config4) == original_config4
      assert File.read!(gui4) =~ "set :theme, :catppuccin_latte"
    end

    test "Finish omits config secrets from logs, rejects unowned copies, and restores retargeted config" do
      dir = tmp_dir()
      ctx = start_editor("")
      test_pid = self()

      # 1. Pair divergence + config rollback conflict never leaks config file bytes (secrets) to warning log.
      config1 = Path.join(dir, "config_secret.exs")
      gui1 = Path.join(dir, "gui_secret.exs")
      secret_token = "SECRET_TOKEN_CR20_#{System.unique_integer([:positive])}"

      original_config1 =
        "use Minga.Config\n# #{secret_token}\nset :theme, :catppuccin_latte\n"

      original_gui1 = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(config1, original_config1)
      File.write!(gui1, original_gui1)
      File.chmod!(config1, 0o600)
      File.chmod!(gui1, 0o600)

      writer1 =
        start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w_sec)

      newer_config1 = "use Minga.Config\nset :tab_width, 9\n"

      proxy1 =
        spawn_link(fn ->
          proxy_real_writer_clear_loop(
            writer1,
            fn -> :ok end,
            fn -> File.write!(config1, newer_config1) end
          )
        end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          st1 =
            OnboardingCommands.open(sync_state(ctx),
              origin: :setup,
              config_path: config1,
              gui_settings_path: gui1
            )
            |> OnboardingCommands.set_theme(:astrodark)
            |> OnboardingCommands.finish(writer_server: proxy1)

          assert %Onboarding{} = onb1 = current_onboarding(st1)
          assert onb1.save_error =~ "restored"
        end)

      assert log =~ "Setup config/settings pair diverged"
      refute log =~ secret_token

      # 2. Unconfirmed :worker_lost config.exs replacement with identical bytes (mismatched inode)
      # stays :ambiguous and does NOT proceed to clear gui_settings.exs.
      config2 = Path.join(dir, "config_ext.exs")
      gui2 = Path.join(dir, "gui_ext.exs")
      File.write!(config2, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui2, original_gui1)
      File.chmod!(config2, 0o600)
      File.chmod!(gui2, 0o600)

      writer2 =
        start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w_ext)

      st2 =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer2,
          config_write_opts: [
            write_fn: fn target_info, bytes, _stat, opts ->
              # External atomic save lands identical bytes (new inode); worker lost with wrong identity.
              :ok = Writer.write_target_preserving(target_info, bytes)
              observer = Keyword.get(opts, :commit_observer)

              if match?({_pid, _token}, observer) do
                {pid, token} = observer
                send(pid, {:staged_identity, token, {0, 0, 999_999_999, :regular}})
              end

              spawn_simulated_participant(observer, fn -> {:unconfirmed, :worker_lost} end)
              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "Could not confirm"
      assert File.read!(gui2) == original_gui1

      # 3. Config symlink retargeted after config write and before GUI clear refusal or exit ->
      # rollback_config restores original target config3_a while preserving config3_link -> config3_b.
      config3_a = Path.join(dir, "config3_a.exs")
      config3_b = Path.join(dir, "config3_b.exs")
      config3_link = Path.join(dir, "config3.exs")
      gui3 = Path.join(dir, "gui3_retarget.exs")
      original_config3_a = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      stale_config3_b = "use Minga.Config\nset :theme, :catppuccin_frappe\n"

      File.write!(config3_a, original_config3_a)
      File.write!(config3_b, stale_config3_b)
      File.chmod!(config3_a, 0o600)
      File.chmod!(config3_b, 0o600)
      File.ln_s!(config3_a, config3_link)
      File.write!(gui3, original_gui1)

      # Subcase A: GUI clear refuses with :eacces after config3_link retargets.
      gated3a = start_gated_writer(test_pid, gui3)

      init3a =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config3_link,
          gui_settings_path: gui3
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task3a =
        Task.async(fn ->
          OnboardingCommands.finish(init3a, writer_server: gated3a)
        end)

      assert_receive {:clear_options_called, ^gated3a}
      File.rm!(config3_link)
      File.ln_s!(config3_b, config3_link)
      send(gated3a, {:reply_clear, {:error, :eacces}})

      st3a = Task.await(task3a, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb3a = current_onboarding(st3a)
      assert onb3a.save_error =~ "permission denied"
      assert onb3a.save_error =~ config3_a
      assert onb3a.save_error =~ "restored original target"
      assert File.read!(config3_a) == original_config3_a
      assert File.read!(config3_b) == stale_config3_b
      assert File.read_link!(config3_link) == config3_b

      # Subcase B: GUI writer exits before participant starts after config3_link retargets.
      File.rm!(config3_link)
      File.ln_s!(config3_a, config3_link)
      gated3b = start_gated_writer(test_pid, gui3)

      init3b =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config3_link,
          gui_settings_path: gui3
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task3b =
        Task.async(fn ->
          OnboardingCommands.finish(init3b, writer_server: gated3b)
        end)

      assert_receive {:clear_options_called, ^gated3b}
      File.rm!(config3_link)
      File.ln_s!(config3_b, config3_link)
      Process.exit(gated3b, :kill)

      st3b = Task.await(task3b, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb3b = current_onboarding(st3b)
      assert onb3b.save_error =~ "settings writer exited"
      assert onb3b.save_error =~ config3_a
      assert onb3b.save_error =~ "restored original target"
      assert File.read!(config3_a) == original_config3_a
      assert File.read!(config3_b) == stale_config3_b
      assert File.read_link!(config3_link) == config3_b
    end

    test "Finish runs off the Editor process via EffectScheduler and guards duplicate Finish actions" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.open(st,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
      end)

      # First Finish schedules onto EffectScheduler; Editor remains responsive while writer waits.
      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.finish(st, writer_server: gated_writer)
      end)

      assert_receive {:clear_options_called, ^gated_writer}

      # Editor GenServer is NOT frozen while Finish is awaiting writer_server.
      live_state = state(ctx)
      assert %Onboarding{saving?: true} = current_onboarding(live_state)

      # Duplicate Finish while saving is ignored (no second clear_options message).
      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.finish(st, writer_server: gated_writer)
      end)

      refute_receive {:clear_options_called, ^gated_writer}, 50

      send(gated_writer, {:reply_clear, :ok})

      # Synchronize through the Editor after EffectScheduler delivers the outcome.
      await_onboarding_closed(ctx.editor)
      assert current_onboarding(state(ctx)) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
    end

    test "Finish surfaces rollback failure with recovery information in save_error" do
      dir = tmp_dir()
      config_dir = Path.join(dir, "cfg")
      File.mkdir_p!(config_dir)
      File.chmod!(config_dir, 0o755)
      on_exit(fn -> File.chmod(config_dir, 0o755) end)

      config_path = Path.join(config_dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      test_pid = self()
      gated_writer = start_gated_writer(test_pid, gui_path)
      ctx = start_editor("")

      initial_state =
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      finish_task =
        Task.async(fn ->
          OnboardingCommands.finish(initial_state, writer_server: gated_writer)
        end)

      assert_receive {:clear_options_called, ^gated_writer}
      # Block rollback of config_path while settings clear fails.
      File.chmod!(config_dir, 0o555)
      send(gated_writer, {:reply_clear, {:error, :eacces}})

      st = Task.await(finish_task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "rollback"
      assert onb.save_error =~ "Recovery:"
      assert onb.save_error =~ config_path
      assert onb.save_error =~ gui_path
    end

    test "Ctrl-G does not dismiss the onboarding modal while saving?: true" do
      ctx = start_editor("")
      st = open_setup(state(ctx))

      saving_onb = Onboarding.begin_save(current_onboarding(st), make_ref())

      saving_state =
        MingaEditor.Shell.Traditional.ModalWorkflow.transition(st, {:onboarding, saving_onb})

      {:handled, after_interrupt} =
        MingaEditor.Input.Interrupt.handle_key(saving_state, ?g, MingaEditor.Input.mod_ctrl())

      assert %Onboarding{saving?: true} = current_onboarding(after_interrupt)

      idle_state =
        MingaEditor.Shell.Traditional.ModalWorkflow.transition(
          saving_state,
          {:onboarding, Onboarding.clear_saving(saving_onb)}
        )

      {:handled, after_idle_interrupt} =
        MingaEditor.Input.Interrupt.handle_key(idle_state, ?g, MingaEditor.Input.mod_ctrl())

      assert current_onboarding(after_idle_interrupt) == nil
    end

    test "ignores stale OnboardingSave outcomes and surfaces outcomes when dismissed or preempted" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      ctx = start_editor("")

      base_state =
        OnboardingCommands.open(state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      live_onb = current_onboarding(base_state)

      req =
        MingaEditor.Effects.OnboardingSave.request(config_path, gui_path, %{theme: :astrodark})

      saving_onb = Onboarding.begin_save(live_onb, req.id)

      saving_state =
        base_state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.transition({:onboarding, saving_onb})
        |> then(fn s ->
          %{
            s
            | interaction:
                MingaEditor.State.Interaction.start_onboarding_save(
                  s.interaction,
                  req.id,
                  saving_onb
                )
          }
        end)

      # Stale/unmatched request id is ignored without disturbing the active save or modal.
      wrong_req =
        MingaEditor.Effects.OnboardingSave.request(config_path, gui_path, %{theme: :astrodark})

      {after_stale, _} =
        MingaEditor.Effects.OnboardingSave.apply(
          saving_state,
          MingaEditor.Effect.Outcome.completed(wrong_req, :committed)
        )

      assert %Onboarding{saving?: true} = current_onboarding(after_stale)
      assert MingaEditor.State.Interaction.onboarding_save?(after_stale.interaction)

      # Dismissed (:none) + failure re-opens the wizard with save_error and logs an error card.
      dismissed_state = MingaEditor.Shell.Traditional.ModalWorkflow.close(saving_state)
      assert current_onboarding(dismissed_state) == nil

      {reopened_state, _} =
        MingaEditor.Effects.OnboardingSave.apply(
          dismissed_state,
          MingaEditor.Effect.Outcome.failed(req, {:save_error, "permission denied"})
        )

      assert %Onboarding{saving?: false, save_error: "permission denied", theme: :astrodark} =
               current_onboarding(reopened_state)

      refute MingaEditor.State.Interaction.onboarding_save?(reopened_state.interaction)

      assert Enum.any?(
               MingaEditor.UI.NotificationCenter.list(reopened_state.feedback.notifications),
               &(&1.level == :error and &1.body == "permission denied")
             )

      # Preempted by another modal + failure keeps the preempting modal and records an error card.
      other_onb =
        Onboarding.new(
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path,
          rollback_snapshot: live_onb.rollback_snapshot
        )

      req2 =
        MingaEditor.Effects.OnboardingSave.request(config_path, gui_path, %{theme: :astrodark})

      preempted_state =
        base_state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.transition({:onboarding, other_onb})
        |> then(fn s ->
          %{
            s
            | interaction:
                MingaEditor.State.Interaction.start_onboarding_save(
                  s.interaction,
                  req2.id,
                  saving_onb
                )
          }
        end)

      {after_preempted_fail, _} =
        MingaEditor.Effects.OnboardingSave.apply(
          preempted_state,
          MingaEditor.Effect.Outcome.failed(req2, {:save_error, "disk full"})
        )

      assert %Onboarding{save_request_id: nil, save_error: ""} =
               current_onboarding(after_preempted_fail)

      assert Enum.any?(
               MingaEditor.UI.NotificationCenter.list(
                 after_preempted_fail.feedback.notifications
               ),
               &(&1.level == :error and &1.body == "disk full")
             )

      # Preempted by another modal + success applies draft and surfaces a notice without closing the active modal.
      req3 =
        MingaEditor.Effects.OnboardingSave.request(config_path, gui_path, %{
          editing_model: :cua,
          theme: :astrodark,
          font_family: "Menlo",
          font_size: 13,
          font_ligatures: true
        })

      preempted_success_state =
        base_state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.transition({:onboarding, other_onb})
        |> then(fn s ->
          %{
            s
            | interaction:
                MingaEditor.State.Interaction.start_onboarding_save(
                  s.interaction,
                  req3.id,
                  saving_onb
                )
          }
        end)

      {after_preempted_ok, _} =
        MingaEditor.Effects.OnboardingSave.apply(
          preempted_success_state,
          MingaEditor.Effect.Outcome.completed(req3, :committed)
        )

      assert %Onboarding{save_request_id: nil} = current_onboarding(after_preempted_ok)
      assert after_preempted_ok.interaction.editing_model == :cua

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(after_preempted_ok) =~
               "Setup saved to"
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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(16)
        |> OnboardingCommands.finish(writer_server: writer)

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
        |> OnboardingCommands.finish(writer_server: writer)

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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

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
        OnboardingCommands.open(sync_state(ctx),
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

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
  end

  describe "gui_action decoding for 0x94..0xA2" do
    test "decodes onboarding_set_available_fonts splitting, trimming, and filtering empties" do
      raw = "  JetBrains Mono \n\n SF Mono\n   \nFira Code"

      assert {:ok, {:onboarding_set_available_fonts, ["JetBrains Mono", "SF Mono", "Fira Code"]}} =
               ProtocolGUI.decode_gui_action(
                 Opcodes.gui_action_onboarding_set_available_fonts(),
                 <<byte_size(raw)::16, raw::binary>>
               )
    end
  end

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp sync_state(ctx), do: %{state(ctx) | effect_scheduler: nil}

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

  defp start_gated_writer(test_pid, gui_path) do
    spawn(fn -> gated_writer_loop(test_pid, gui_path) end)
  end

  defp gated_writer_loop(test_pid, gui_path) do
    receive do
      {:"$gen_call", from, {:preflight_clear, _names, _expected_path}} ->
        reply =
          with {:ok, target_info} <- Minga.Config.Writer.inspect_target(gui_path) do
            {pre_stamp, pre_hash} =
              case target_info do
                %{exists?: true, target_path: target_path, stat: %File.Stat{} = stat} ->
                  {Minga.Project.WriteTarget.regular_stamp(stat),
                   :crypto.hash(:sha256, File.read!(target_path))}

                _other ->
                  {nil, nil}
              end

            {:ok,
             %{
               target_info: target_info,
               expected_bytes:
                 "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n",
               write_needed?: target_info.exists?,
               expected_stamp: pre_stamp,
               expected_content_hash: pre_hash
             }}
          end

        GenServer.reply(from, reply)
        gated_writer_loop(test_pid, gui_path)

      {:"$gen_call", from, {:clear_options, _names, opts}} ->
        send(test_pid, {:clear_options_called, self()})
        observer = Keyword.get(opts, :commit_observer)

        receive do
          {:reply_clear, result} ->
            GenServer.reply(from, result)

          {:reply_with_participant, status_fn, result} ->
            spawn_simulated_participant(observer, status_fn)
            GenServer.reply(from, result)

          {:crash_with_participant, status_fn} ->
            spawn_simulated_participant(observer, status_fn)
            Process.exit(self(), :kill)

          :crash_without_reply ->
            Process.exit(self(), :kill)
        end
    end
  end

  defp proxy_inplace_edit_writer_loop(real_writer, gui_path, edited_gui) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_inplace_edit_writer_loop(real_writer, gui_path, edited_gui)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        File.write!(gui_path, edited_gui)
        GenServer.reply(from, Writer.clear_options(real_writer, names, opts))
    end
  end

  defp proxy_unconfirmed_committed_clear_loop(real_writer, on_clear \\ fn -> :ok end) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_unconfirmed_committed_clear_loop(real_writer, on_clear)

      {:"$gen_call", from, {:clear_options, _names, opts}} ->
        # Install the cleared overlay on disk directly without updating real_writer's cache,
        # simulating an unconfirmed commit whose receipt was lost after renameat.
        expected_target = Keyword.fetch!(opts, :expected_target)
        expected_stamp = Keyword.fetch!(opts, :expected_stamp)
        expected_hash = Keyword.fetch!(opts, :expected_content_hash)

        cleared_bytes =
          "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"

        proxy_token = make_ref()

        :ok =
          Writer.write_target_preserving(
            expected_target,
            cleared_bytes,
            nil,
            expected_stamp: expected_stamp,
            expected_content_hash: expected_hash,
            commit_observer: {self(), proxy_token}
          )

        forward_proxy_staged_identity(proxy_token, Keyword.get(opts, :commit_observer))
        flush_proxy_observer(proxy_token)

        on_clear.()

        spawn_simulated_participant(
          Keyword.get(opts, :commit_observer),
          fn -> {:unconfirmed, :helper_terminated} end
        )

        GenServer.reply(from, {:error, :write_outcome_unconfirmed})
        proxy_unconfirmed_committed_clear_loop(real_writer, on_clear)

      {:"$gen_call", from, {:reconcile_cleared_options, names, preflight}} ->
        GenServer.reply(from, Writer.reconcile_cleared_options(real_writer, names, preflight))
        proxy_unconfirmed_committed_clear_loop(real_writer, on_clear)
    end
  end

  defp proxy_real_writer_clear_loop(real_writer, before_clear, after_clear) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        before_clear.()
        result = Writer.clear_options(real_writer, names, opts)
        after_clear.()
        GenServer.reply(from, result)
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:reconcile_cleared_options, names, preflight}} ->
        GenServer.reply(from, Writer.reconcile_cleared_options(real_writer, names, preflight))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:restore_cleared_overlay, clear_receipt, opts}} ->
        GenServer.reply(from, Writer.restore_cleared_overlay(real_writer, clear_receipt, opts))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:sync_restored_overlay, clear_receipt}} ->
        GenServer.reply(from, Writer.sync_restored_overlay(real_writer, clear_receipt))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)
    end
  end

  defp proxy_crash_committed_clear_loop(real_writer, after_commit, forward_receipt? \\ false) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_crash_committed_clear_loop(real_writer, after_commit, forward_receipt?)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        observer = Keyword.get(opts, :commit_observer)
        proxy_token = make_ref()
        inner_opts = Keyword.put(opts, :commit_observer, {self(), proxy_token})
        :ok = Writer.clear_options(real_writer, names, inner_opts)
        forward_proxy_staged_identity(proxy_token, observer)

        if forward_receipt? do
          forward_proxy_clear_receipt(proxy_token, observer)
        end

        flush_proxy_observer(proxy_token)
        after_commit.()
        spawn_simulated_participant(observer, fn -> :committed end)
        Process.exit(self(), :kill)
    end
  end

  defp forward_proxy_staged_identity(proxy_token, {caller_pid, caller_token}) do
    receive do
      {:staged_identity, ^proxy_token, identity} ->
        send(caller_pid, {:staged_identity, caller_token, identity})
    after
      0 -> :ok
    end
  end

  defp forward_proxy_staged_identity(_proxy_token, _observer), do: :ok

  defp forward_proxy_clear_receipt(proxy_token, {caller_pid, caller_token}) do
    receive do
      {:clear_receipt, ^proxy_token, clear_receipt} ->
        send(caller_pid, {:clear_receipt, caller_token, clear_receipt})
    after
      0 -> :ok
    end
  end

  defp forward_proxy_clear_receipt(_proxy_token, _observer), do: :ok

  defp flush_proxy_observer(proxy_token) do
    receive do
      {:native_save_participant, ^proxy_token, _worker} -> flush_proxy_observer(proxy_token)
      {:native_save_outcome, ^proxy_token, _status} -> flush_proxy_observer(proxy_token)
      {:clear_receipt, ^proxy_token, _receipt} -> flush_proxy_observer(proxy_token)
      {:staged_identity, ^proxy_token, _identity} -> flush_proxy_observer(proxy_token)
    after
      0 -> :ok
    end
  end

  defp spawn_simulated_participant({pid, token}, status_fn) do
    worker =
      spawn(fn ->
        receive do
          :run ->
            status = status_fn.()
            send(pid, {:native_save_outcome, token, status})
        end
      end)

    send(pid, {:native_save_participant, token, worker})
    send(worker, :run)
  end

  defp spawn_simulated_participant(nil, _status_fn), do: :ok

  defp await_onboarding_closed(editor) do
    scheduler = Minga.Test.Call.state(editor).effect_scheduler
    wait_until_effect_idle(editor, scheduler)
  end

  defp wait_until_effect_idle(editor, scheduler) do
    st = Minga.Test.Call.state(editor)

    if current_onboarding(st) == nil and
         not MingaEditor.EffectScheduler.active?(scheduler, MingaEditor.Effects.OnboardingSave) do
      :ok
    else
      # Synchronize on the Editor/scheduler GenServers instead of sleeping.
      _ = :sys.get_state(scheduler)
      _ = :sys.get_state(editor)
      wait_until_effect_idle(editor, scheduler)
    end
  end
end
