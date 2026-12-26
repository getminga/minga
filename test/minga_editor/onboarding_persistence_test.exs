defmodule MingaEditor.OnboardingPersistenceTest do
  # The real Loader can reconcile application extension contributions while preparing a config.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  import Bitwise, only: [band: 2]

  alias Minga.Config.Loader
  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Config.WriterHistory
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Onboarding, as: OnboardingInput
  alias MingaEditor.RenderModel.UI.OnboardingBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Appearance, Frontend, Interaction, Onboarding}
  alias MingaEditor.UI.Theme

  @moduletag timeout: 30_000

  describe "persistence, rollback, and recovery" do
    test "font stepper and menu zoom increments save cumulative font_size on Finish" do
      wizard_base = persistence_state()
      st = open_setup(wizard_base, available_fonts: ["JetBrains Mono", "SF Mono"])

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
    end

    test "first-run on Linux without Menlo reconciles to a real available font so dropdown, preview, and saved config agree" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})

      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      assert Options.get(opts, :font_family) == "Menlo"
      base = wizard_base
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
      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      base = wizard_base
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

      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      st = %{wizard_base | interaction: %{wizard_base.interaction | options_server: opts}}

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

      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      base = wizard_base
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

      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      base = wizard_base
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

      wizard_base = persistence_state()
      opts = start_supervised!({Options, name: nil})
      {:ok, _} = Options.set(opts, :editing_model, :vim)
      {:ok, _} = Options.set(opts, :font_size, 13)
      st = %{wizard_base | interaction: %{wizard_base.interaction | options_server: opts}}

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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

    test "Finish refuses preflight failure without creating config.exs, and leaves newly created config.exs in place with incomplete rollback when clear_options fails" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")

      blocker = Path.join(dir, "not_a_dir")
      File.write!(blocker, "file")
      bad_gui_path = Path.join(blocker, "gui_settings.exs")
      bad_writer = start_supervised!({Writer, name: nil, path: bad_gui_path, debounce_ms: 10_000})

      wizard_base = persistence_state()

      st_preflight_fail =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: bad_gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: bad_writer)

      assert %Onboarding{} = onb_preflight = current_onboarding(st_preflight_fail)
      assert onb_preflight.save_error =~ "parent path is not a directory"
      refute File.exists?(config_path)

      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(gui_path, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      File.chmod!(gui_path, 0o600)
      gated = start_gated_writer(self(), gui_path)

      setup_state =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task = Task.async(fn -> OnboardingCommands.finish(setup_state, writer_server: gated) end)
      assert_receive {:clear_options_called, ^gated}
      send(gated, {:reply_clear, {:error, :eacces}})

      st = Task.await(task, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "incomplete rollback"
      assert onb.save_error =~ "left in place"
      assert onb.save_error =~ Path.basename(config_path)
      assert onb.save_error =~ "Recovery: inspect"
      assert File.exists?(config_path)

      st = OnboardingCommands.cancel(st)
      assert current_onboarding(st) == nil
      assert File.exists?(config_path)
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

      # After the user repairs permissions to 0o600, retrying Finish succeeds and preserves :wrap.
      File.chmod!(gui_target, 0o600)
      st2 = OnboardingCommands.finish(st, writer_server: writer)
      assert current_onboarding(st2) == nil
      assert File.read!(config_target) =~ "set(:theme, :astrodark)"
      saved_gui = File.read!(gui_target)
      assert saved_gui =~ "set :wrap, true"
      refute saved_gui =~ "set :theme"
    end

    test "Finish reloads repaired 0o600 overlay even when Writer started healthy before 0o600 -> 0o400 -> 0o600" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(config_path, original_config)
      File.write!(gui_path, original_gui)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_path, 0o600)
      config_inode = File.stat!(config_path).inode

      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      wizard_base = persistence_state()

      # Permissions break after Writer loaded cleanly.
      File.chmod!(gui_path, 0o400)
      on_exit(fn -> File.chmod(gui_path, 0o600) end)

      st1 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer)

      assert %Onboarding{} = onb1 = current_onboarding(st1)
      assert onb1.save_error =~ "permission denied"
      assert File.stat!(config_path).inode == config_inode
      assert File.read!(config_path) == original_config

      # Repair permissions back to 0o600: a fresh Finish reloads the repaired overlay and succeeds.
      File.chmod!(gui_path, 0o600)
      st2 = OnboardingCommands.finish(st1, writer_server: writer)
      assert current_onboarding(st2) == nil
      assert File.read!(config_path) =~ "set(:theme, :astrodark)"
      saved_gui = File.read!(gui_path)
      assert saved_gui =~ "set :wrap, true"
      refute saved_gui =~ "set :theme"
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      # Valid parenthesized directive already in gui_settings.exs at Writer startup is preserved.
      config1 = Path.join(dir, "config1.exs")
      gui1 = Path.join(dir, "gui1.exs")
      File.write!(config1, "use Minga.Config\n")
      File.write!(gui1, "use Minga.Config\n\nset(:theme, :catppuccin_latte)\nset(:wrap, true)\n")
      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :p1)

      st1 =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      # Case 1: Writer exits before starting NativeAtomicSave (no commit participant spawned).
      gated_writer_early = start_gated_writer(test_pid, gui_path)

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
      assert onb7.save_error =~ "Confirmed write to"
      assert onb7.save_error =~ config7
      assert onb7.save_error =~ "could not confirm whether"
      assert onb7.save_error =~ gui7_target_a
      assert onb7.save_error =~ gui7_link
      assert onb7.save_error =~ "preserve any newer edits"
      assert File.read!(config7) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(gui7_target_a) == original_gui7

      # Case 7b: Symlinked gui_settings.exs retargets while native helper terminates without committing
      # (:helper_terminated) and gui_target_a still matches preflight -> rolls back config7b cleanly.
      config7b = Path.join(dir, "config7b.exs")
      gui7b_target_a = Path.join(dir, "gui7b_target_a.exs")
      gui7b_target_b = Path.join(dir, "gui7b_target_b.exs")
      gui7b_link = Path.join(dir, "gui7b_link.exs")
      original_config7b = "use Minga.Config\nset :theme, :catppuccin_latte\n"

      File.write!(config7b, original_config7b)
      File.write!(gui7b_target_a, original_gui7)
      File.write!(gui7b_target_b, cleared_gui7)
      File.chmod!(config7b, 0o600)
      File.chmod!(gui7b_target_a, 0o600)
      File.chmod!(gui7b_target_b, 0o600)
      File.ln_s!(gui7b_target_a, gui7b_link)

      gated7b = start_gated_writer(test_pid, gui7b_link)

      retarget_term_state =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config7b,
          gui_settings_path: gui7b_link
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task7b =
        Task.async(fn ->
          OnboardingCommands.finish(retarget_term_state, writer_server: gated7b)
        end)

      assert_receive {:clear_options_called, ^gated7b}
      File.rm!(gui7b_link)
      File.ln_s!(gui7b_target_b, gui7b_link)

      send(
        gated7b,
        {:reply_with_participant, fn -> {:unconfirmed, :helper_terminated} end,
         {:error, :write_outcome_unconfirmed}}
      )

      st7b = Task.await(task7b, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb7b = current_onboarding(st7b)
      assert onb7b.save_error =~ "did not commit"
      assert onb7b.save_error =~ gui7b_target_a
      assert onb7b.save_error =~ gui7b_link
      assert onb7b.save_error =~ "restored"
      assert onb7b.save_error =~ config7b
      refute onb7b.save_error =~ "write outcome could not be confirmed"
      refute onb7b.save_error =~ "Recovery:"
      assert File.read!(config7b) == original_config7b
      assert File.read!(gui7b_target_a) == original_gui7
      assert File.read!(gui7b_target_b) == cleared_gui7

      # Case 8: Missing config.exs created by Finish is replaced by a newer read-only file before rollback;
      # stopped rollback fails inspection with :eacces, stays :ambiguous, and does not advise removal.
      config8 = Path.join(dir, "config8.exs")
      gui8 = Path.join(dir, "gui8.exs")
      File.write!(gui8, "use Minga.Config\n\nset :theme, :catppuccin_latte\n")
      gated8 = start_gated_writer(test_pid, gui8)
      on_exit(fn -> File.chmod(config8, 0o644) end)

      ro_replace_state =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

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
              handle_proxy_a_after_preflight(from, real_writer_a, names, expected_path, [])

            {:"$gen_call", from, {:preflight_clear, names, expected_path, preflight_opts}} ->
              handle_proxy_a_after_preflight(
                from,
                real_writer_a,
                names,
                expected_path,
                preflight_opts
              )
          end
        end)

      st_a =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      assert onb.save_error =~ "did not commit"
      assert onb.save_error =~ "restored"
      assert onb.save_error =~ config_path
      assert onb.save_error =~ gui_path
      refute onb.save_error =~ "write outcome could not be confirmed"
      refute onb.save_error =~ "Recovery:"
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      # Subcase 1: helper fails unconfirmed (:helper_terminated) after replacing config.exs with intended bytes.
      config1 = Path.join(dir, "config1.exs")
      gui1 = Path.join(dir, "gui1.exs")
      File.write!(config1, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui1, "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n")
      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w1)

      st1 =
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()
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
            OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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
        OnboardingCommands.open(wizard_base,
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

      # 4. Unconfirmed config.exs write where config symlink moved after staged commit ->
      # reconciles config_a directly via staged_identity and restores original target cleanly.
      config4_a = Path.join(dir, "config4_a.exs")
      config4_b = Path.join(dir, "config4_b.exs")
      config4_link = Path.join(dir, "config4_link.exs")
      gui4_link = Path.join(dir, "gui4_retarget.exs")
      original_config4_a = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      stale_config4_b = "use Minga.Config\nset :theme, :catppuccin_frappe\n"

      File.write!(config4_a, original_config4_a)
      File.write!(config4_b, stale_config4_b)
      File.chmod!(config4_a, 0o600)
      File.chmod!(config4_b, 0o600)
      File.ln_s!(config4_a, config4_link)
      File.write!(gui4_link, original_gui1)

      writer4 =
        start_supervised!({Writer, name: nil, path: gui4_link, debounce_ms: 10_000}, id: :w4_r)

      st4a =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config4_link,
          gui_settings_path: gui4_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: writer4,
          config_write_opts: [
            write_fn: fn target_info, bytes, stat, opts ->
              {observer, other_opts} = Keyword.pop(opts, :commit_observer)
              :ok = Writer.write_target_preserving(target_info, bytes, stat, other_opts)
              File.rm!(config4_link)
              File.ln_s!(config4_b, config4_link)
              spawn_simulated_participant(observer, fn -> {:unconfirmed, :worker_lost} end)
              {:error, :write_outcome_unconfirmed}
            end
          ]
        )

      assert %Onboarding{} = onb4a = current_onboarding(st4a)
      assert onb4a.save_error =~ config4_a
      assert onb4a.save_error =~ "restored original target"
      assert File.read!(config4_a) == original_config4_a
      assert File.read!(config4_b) == stale_config4_b
      assert File.read!(gui4_link) == original_gui1

      # 5. Known :committed GUI clear when verification of gui_a fails (and config rollback fails) ->
      # preserves committed GUI outcome, never claims GUI was not updated, and names gui_a.
      config5 = Path.join(dir, "config5_pair.exs")
      gui5_a = Path.join(dir, "gui5_a.exs")
      gui5_b = Path.join(dir, "gui5_b.exs")
      gui5_link = Path.join(dir, "gui5_pair.exs")
      original_config5 = "use Minga.Config\nset :theme, :catppuccin_latte\n"

      File.write!(config5, original_config5)
      File.write!(gui5_a, original_gui1)
      File.write!(gui5_b, original_gui1)
      File.chmod!(config5, 0o600)
      File.chmod!(gui5_a, 0o600)
      File.chmod!(gui5_b, 0o600)
      File.ln_s!(gui5_a, gui5_link)

      gated5 = start_gated_writer(test_pid, gui5_link)

      init5 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config5,
          gui_settings_path: gui5_link
        )
        |> OnboardingCommands.set_theme(:astrodark)

      task5 =
        Task.async(fn ->
          OnboardingCommands.finish(init5,
            writer_server: gated5,
            config_write_opts: [
              restore_fn: fn _target_info, _bytes, _stat, _opts -> {:error, :enospc} end
            ]
          )
        end)

      assert_receive {:clear_options_called, ^gated5}

      # Simulate participant committed GUI clear, then gui5_a changed and gui5_link moved before verification.
      File.write!(gui5_a, "use Minga.Config\n\nset :tab_width, 8\n")
      File.rm!(gui5_link)
      File.ln_s!(gui5_b, gui5_link)

      send(
        gated5,
        {:reply_with_participant, fn -> :committed end, {:error, :write_outcome_unconfirmed}}
      )

      st5 = Task.await(task5, Application.fetch_env!(:ex_unit, :assert_receive_timeout))
      assert %Onboarding{} = onb5 = current_onboarding(st5)
      assert onb5.save_error =~ gui5_a
      assert onb5.save_error =~ "clear committed before verification failed"
      refute onb5.save_error =~ "was not updated"
      refute onb5.save_error =~ "still holds your previous settings"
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

      # The editor can answer while the writer is held, and a duplicate admits no new work.
      live_state = state(ctx)
      assert %Onboarding{saving?: true, save_request_id: save_id} = current_onboarding(live_state)
      assert EffectScheduler.admitted?(live_state.effect_scheduler, save_id)
      before_duplicate = EffectScheduler.stats(live_state.effect_scheduler)

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.finish(st, writer_server: gated_writer)
      end)

      assert EffectScheduler.stats(live_state.effect_scheduler) == before_duplicate
      assert %Onboarding{save_request_id: ^save_id} = current_onboarding(state(ctx))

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
      wizard_base = persistence_state()

      initial_state =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()
      st = open_setup(wizard_base)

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
      wizard_base = persistence_state()

      base_state =
        OnboardingCommands.open(wizard_base,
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

      # Concurrent Settings edit to :font_size while async Finish is in flight is preserved instead of overwritten.
      {:ok, 17} =
        Minga.Config.Options.set(
          preempted_success_state.interaction.options_server,
          :font_size,
          17
        )

      {after_preempted_ok, _} =
        MingaEditor.Effects.OnboardingSave.apply(
          preempted_success_state,
          MingaEditor.Effect.Outcome.completed(req3, :committed)
        )

      assert %Onboarding{save_request_id: nil} = current_onboarding(after_preempted_ok)
      assert after_preempted_ok.interaction.editing_model == :cua

      assert Minga.Config.Options.get(
               after_preempted_ok.interaction.options_server,
               :font_size
             ) == 17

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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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
      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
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

    test "Finish pair compensation hands off queued edits across Writer restart and surfaces lost edits when Writer stays unavailable" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"

      # Subcase A: Writer exits during restore_cleared_overlay and stays unavailable ->
      # disk gui_a is restored and save_error explicitly identifies the lost queued edit keys.
      config_a = Path.join(dir, "config_a.exs")
      gui_a = Path.join(dir, "gui_a.exs")
      File.write!(config_a, original_config)
      File.write!(gui_a, original_gui)
      File.chmod!(config_a, 0o600)
      File.chmod!(gui_a, 0o600)

      writer_a =
        start_supervised!({Writer, name: nil, path: gui_a, debounce_ms: 10_000}, id: :w_unavail_a)

      assert :ok = Writer.persist(writer_a, :wrap, true)
      assert :ok = Writer.persist(writer_a, :font_size, 15)

      proxy_a =
        spawn(fn ->
          proxy_crash_on_restore_loop(writer_a, fn ->
            File.write!(config_a, "use Minga.Config\n# external change\n")
          end)
        end)

      st_a =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_a,
          gui_settings_path: gui_a
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy_a)

      assert %Onboarding{} = onb_a = current_onboarding(st_a)
      assert onb_a.save_error =~ "restored"
      assert onb_a.save_error =~ ":font_size"
      assert onb_a.save_error =~ ":wrap"
      assert onb_a.save_error =~ "could not be re-queued"
      assert File.read!(gui_a) == original_gui

      # Subcase B: Named Writer crashes during restore_cleared_overlay while a replacement
      # registers under the same name -> handoff via sync_restored_overlay preserves :font_size.
      config_b = Path.join(dir, "config_b.exs")
      gui_b = Path.join(dir, "gui_b.exs")
      File.write!(config_b, original_config)
      File.write!(gui_b, original_gui)
      File.chmod!(config_b, 0o600)
      File.chmod!(gui_b, 0o600)

      reg_name = :"onboarding_handoff_reg_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg_name})
      via_writer = {:via, Registry, {reg_name, :writer}}

      writer_b1 =
        start_supervised!({Writer, name: nil, path: gui_b, debounce_ms: 10_000}, id: :w_handoff_1)

      assert :ok = Writer.persist(writer_b1, :font_size, 15)

      proxy_b =
        spawn(fn ->
          {:ok, _} = Registry.register(reg_name, :writer, :ok)

          proxy_restart_on_restore_loop(
            reg_name,
            via_writer,
            writer_b1,
            gui_b,
            fn -> File.write!(config_b, "use Minga.Config\n# external change\n") end
          )
        end)

      on_exit(fn ->
        if Process.whereis(reg_name) do
          case Registry.lookup(reg_name, :writer) do
            [{pid, _val}] ->
              if Process.alive?(pid) and pid != proxy_b, do: GenServer.stop(pid, :normal, 1_000)

            [] ->
              :ok
          end
        end
      end)

      st_b =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_b,
          gui_settings_path: gui_b
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via_writer)

      assert %Onboarding{} = onb_b = current_onboarding(st_b)
      assert onb_b.save_error =~ "Setup restored"
      refute onb_b.save_error =~ "could not be re-queued"
      assert File.read!(gui_b) == original_gui
      assert :ok = Writer.flush(via_writer)
      assert File.read!(gui_b) =~ "set :font_size, 15"
    end

    test "Finish pair compensation preserves restored queued edits across a second replacement Writer restart before debounce" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_path, original_gui)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_path, 0o600)

      reg_name = :"onboarding_second_restart_reg_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg_name})
      via_writer = {:via, Registry, {reg_name, :writer}}

      writer_1 =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000}, id: :w_sec_1)

      history_scope = :sys.get_state(writer_1).history_scope
      assert :ok = Writer.persist(writer_1, :font_size, 15)

      proxy =
        spawn(fn ->
          {:ok, _} = Registry.register(reg_name, :writer, :ok)

          proxy_restart_on_restore_loop(
            reg_name,
            via_writer,
            writer_1,
            gui_path,
            fn -> File.write!(config_path, "use Minga.Config\n# external change\n") end
          )
        end)

      on_exit(fn ->
        if Process.whereis(reg_name) do
          case Registry.lookup(reg_name, :writer) do
            [{pid, _val}] ->
              if Process.alive?(pid) and pid != proxy, do: GenServer.stop(pid, :normal, 1_000)

            [] ->
              :ok
          end
        end
      end)

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via_writer)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "Setup restored"
      refute onb.save_error =~ "could not be re-queued"
      assert File.read!(gui_path) == original_gui
      assert Writer.pending?(via_writer)

      assert %{font_size: {15, _seq}} =
               WriterHistory.queued_edits(WriterHistory.default_ledger(), history_scope)

      assert [{replacement_1, _}] = Registry.lookup(reg_name, :writer)
      ref_1 = Process.monitor(replacement_1)
      Process.exit(replacement_1, :kill)
      assert_receive {:DOWN, ^ref_1, :process, ^replacement_1, :killed}

      {:ok, replacement_2} =
        GenServer.start(Writer, [path: gui_path, debounce_ms: 10_000], name: via_writer)

      assert Writer.pending?(replacement_2)
      assert :ok = Writer.flush(replacement_2)
      assert File.read!(gui_path) =~ "set :font_size, 15"
      assert WriterHistory.queued_edits(WriterHistory.default_ledger(), history_scope) == %{}
    end

    test "Finish pair compensation carries verified_restored? across harmless post-restore edits on former retargeted file" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      config_path = Path.join(dir, "config.exs")
      gui_a = Path.join(dir, "gui_a.exs")
      gui_b = Path.join(dir, "gui_b.exs")
      gui_link = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      original_gui_b = "use Minga.Config\n\nset :tab_width, 4\n"

      File.write!(config_path, original_config)
      File.write!(gui_a, original_gui_a)
      File.write!(gui_b, original_gui_b)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_a, 0o600)
      File.chmod!(gui_b, 0o600)
      File.ln_s!(gui_a, gui_link)

      real_writer =
        start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000}, id: :w_vrest)

      assert :ok = Writer.persist(real_writer, :wrap, true)

      proxy =
        spawn_link(fn ->
          proxy_unconfirmed_restore_harmless_edit_loop(
            real_writer,
            fn ->
              File.rm!(gui_link)
              File.ln_s!(gui_b, gui_link)
              File.write!(config_path, "use Minga.Config\n# external edit\n")
            end,
            gui_a,
            original_gui_a
          )
        end)

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "Setup restored"
      refute onb.save_error =~ "could not be re-queued"
      assert Writer.pending?(real_writer)
      assert :ok = Writer.flush(real_writer)
      assert File.read!(gui_b) =~ "set :wrap, true"
      assert File.read!(gui_b) =~ "set :tab_width, 4"
    end

    test "Finish reconciles against pre-commit clear intent when an unrelated setting is queued between preflight and clear and post-commit receipt is lost" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_path, original_gui)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_path, 0o600)

      real_writer =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000}, id: :w_intent)

      # Queue unrelated :wrap between preflight_clear and clear_options while proxy crashes without
      # forwarding :clear_receipt (only pre-commit :clear_intent and :staged_identity arrive).
      proxy =
        spawn(fn ->
          proxy_queue_then_crash_clear_loop(
            real_writer,
            fn -> Writer.persist(real_writer, :wrap, true) end,
            fn -> :ok end
          )
        end)

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy)

      assert current_onboarding(st) == nil
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      gui_after = File.read!(gui_path)
      assert gui_after =~ "set :wrap, true"
      refute gui_after =~ "set :theme"

      # When config.exs also diverges after clear commit, OnboardingSave compensates using
      # clear_intent, restores gui_settings.exs, and reports the queued :wrap edit.
      config2 = Path.join(dir, "config2.exs")
      gui2 = Path.join(dir, "gui2.exs")
      File.write!(config2, original_config)
      File.write!(gui2, original_gui)
      File.chmod!(config2, 0o600)
      File.chmod!(gui2, 0o600)

      real_writer2 =
        start_supervised!({Writer, name: nil, path: gui2, debounce_ms: 10_000}, id: :w_intent2)

      proxy2 =
        spawn(fn ->
          proxy_queue_then_crash_clear_loop(
            real_writer2,
            fn -> Writer.persist(real_writer2, :wrap, true) end,
            fn -> File.write!(config2, "use Minga.Config\n# external edit\n") end
          )
        end)

      st2 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: proxy2)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ "Setup restored"
      assert onb2.save_error =~ ":wrap"
      assert File.read!(gui2) == original_gui
    end

    test "Finish pair compensation surfaces lost queued edits when Writer stops cleanly before restore_cleared_overlay runs" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_path, original_gui)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_path, 0o600)

      {:ok, writer} = Writer.start_link(name: nil, path: gui_path, debounce_ms: 10_000)
      assert :ok = Writer.persist(writer, :font_size, 15)

      reg_name = :"onboarding_noproc_proxy_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg_name})
      via_proxy = {:via, Registry, {reg_name, :writer}}

      proxy =
        spawn(fn ->
          {:ok, _} = Registry.register(reg_name, :writer, :ok)

          proxy_real_writer_clear_loop(
            writer,
            fn -> :ok end,
            fn ->
              File.write!(config_path, "use Minga.Config\n# external edit\n")
              :ok = GenServer.stop(writer, :normal)
            end
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy), do: Process.exit(proxy, :kill)
        if Process.alive?(writer), do: GenServer.stop(writer, :normal, 1_000)
      end)

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via_proxy)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "Setup restored"
      assert onb.save_error =~ ":font_size"
      assert onb.save_error =~ "could not be re-queued"
      assert File.read!(gui_path) == original_gui
    end

    test "Finish replays or reports clear_intent queued settings after Writer exits without committing" do
      dir = tmp_dir()
      wizard_base = persistence_state()

      # Case 1: Writer exits after emitting clear_intent while helper aborts; replacement Writer replays :font_size.
      config1 = Path.join(dir, "config1.exs")
      gui1 = Path.join(dir, "gui1.exs")
      original_cfg = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"
      File.write!(config1, original_cfg)
      File.write!(gui1, original_gui)
      File.chmod!(config1, 0o600)
      File.chmod!(gui1, 0o600)

      {:ok, writer1_a} = GenServer.start(Writer, path: gui1, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer1_a), do: GenServer.stop(writer1_a, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer1_a, :font_size, 15)

      reg1 = :"onboarding_noncommit_replay_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg1})
      via1 = {:via, Registry, {reg1, :writer}}

      proxy1 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg1, :writer, :ok)
          proxy_abort_after_intent_with_replacement(writer1_a, reg1, gui1)
        end)

      on_exit(fn ->
        if Process.alive?(proxy1), do: Process.exit(proxy1, :kill)
      end)

      st1 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via1)

      assert %Onboarding{} = onb1 = current_onboarding(st1)
      assert onb1.save_error =~ "settings writer exited"
      assert File.read!(config1) == original_cfg
      assert File.read!(gui1) == original_gui

      assert [{replacement1, _}] = Registry.lookup(reg1, :writer)
      assert Writer.pending?(replacement1)
      assert :ok = Writer.flush(replacement1)
      flushed1 = File.read!(gui1)
      assert flushed1 =~ "set :font_size, 15"
      assert flushed1 =~ "set :wrap, true"
      assert flushed1 =~ "set :theme, :catppuccin_latte"
      if Process.alive?(replacement1), do: GenServer.stop(replacement1, :normal, 1_000)

      # Case 2: No replacement Writer is available after non-commit exit -> lost :font_size is reported explicitly.
      config2 = Path.join(dir, "config2.exs")
      gui2 = Path.join(dir, "gui2.exs")
      File.write!(config2, original_cfg)
      File.write!(gui2, original_gui)
      File.chmod!(config2, 0o600)
      File.chmod!(gui2, 0o600)

      {:ok, writer2} = GenServer.start(Writer, path: gui2, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer2), do: GenServer.stop(writer2, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer2, :font_size, 15)

      reg2 = :"onboarding_noncommit_lost_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg2})
      via2 = {:via, Registry, {reg2, :writer}}

      proxy2 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg2, :writer, :ok)
          proxy_abort_after_intent_without_replacement(writer2)
        end)

      on_exit(fn ->
        if Process.alive?(proxy2), do: Process.exit(proxy2, :kill)
      end)

      st2 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via2)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ ":font_size"
      assert onb2.save_error =~ "could not be preserved"
      assert File.read!(config2) == original_cfg
      assert File.read!(gui2) == original_gui
    end

    test "compensate_diverged_pair refuses to import or flush onto config.exs when gui_settings.exs retargets to config.exs" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_a = Path.join(dir, "gui_a.exs")
      gui_link = Path.join(dir, "gui_settings.exs")

      # Even when original config.exs happens to be valid overlay syntax, GUI compensation must never overwrite it.
      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_a, original_gui_a)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_a, 0o600)
      File.ln_s!(gui_a, gui_link)

      writer =
        start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000},
          id: :w_shared_retarget
        )

      assert :ok = Writer.persist(writer, :font_size, 15)

      reg = :"onboarding_shared_retarget_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg})
      via = {:via, Registry, {reg, :writer}}

      proxy =
        spawn(fn ->
          {:ok, _} = Registry.register(reg, :writer, :ok)

          proxy_real_writer_clear_loop(
            writer,
            fn -> :ok end,
            fn ->
              File.rm!(gui_link)
              File.ln_s!(config_path, gui_link)
            end
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy), do: Process.exit(proxy, :kill)
      end)

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "same target file"
      assert onb.save_error =~ ":font_size"
      assert File.read!(gui_a) == original_gui_a
      assert File.read!(config_path) == original_config

      refute Writer.pending?(writer)
      assert :ok = Writer.flush(writer)
      assert File.read!(config_path) == original_config
      refute File.read!(config_path) =~ "Generated by Minga's native Settings UI"
    end

    test "stopping real Writer inside before_commit preserves accepted pre-clear edits onto replacement or reports them" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      original_cfg = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\nset :wrap, true\n"

      # Case 1: Real Writer killed inside before_commit before staging -> replacement Writer replays :font_size.
      config1 = Path.join(dir, "config_early_1.exs")
      gui1 = Path.join(dir, "gui_early_1.exs")
      File.write!(config1, original_cfg)
      File.write!(gui1, original_gui)
      File.chmod!(config1, 0o600)
      File.chmod!(gui1, 0o600)

      {:ok, writer1} = GenServer.start(Writer, path: gui1, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer1), do: GenServer.stop(writer1, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer1, :font_size, 15)

      reg1 = :"onboarding_early_exit_replay_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg1})
      via1 = {:via, Registry, {reg1, :writer}}

      proxy1 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg1, :writer, :ok)
          proxy_kill_inside_before_commit_loop(writer1, reg1, gui1)
        end)

      on_exit(fn ->
        if Process.alive?(proxy1), do: Process.exit(proxy1, :kill)
      end)

      st1 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via1)

      assert %Onboarding{} = _onb1 = current_onboarding(st1)
      assert File.read!(config1) == original_cfg
      assert File.read!(gui1) == original_gui

      assert [{replacement1, _}] = Registry.lookup(reg1, :writer)
      assert Writer.pending?(replacement1)
      assert :ok = Writer.flush(replacement1)
      flushed1 = File.read!(gui1)
      assert flushed1 =~ "set :font_size, 15"
      assert flushed1 =~ "set :wrap, true"
      if Process.alive?(replacement1), do: GenServer.stop(replacement1, :normal, 1_000)

      # Case 2: Real Writer killed inside before_commit with no replacement -> :font_size is reported in save_error.
      config2 = Path.join(dir, "config_early_2.exs")
      gui2 = Path.join(dir, "gui_early_2.exs")
      File.write!(config2, original_cfg)
      File.write!(gui2, original_gui)
      File.chmod!(config2, 0o600)
      File.chmod!(gui2, 0o600)

      {:ok, writer2} = GenServer.start(Writer, path: gui2, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer2), do: GenServer.stop(writer2, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer2, :font_size, 15)

      reg2 = :"onboarding_early_exit_lost_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg2})
      via2 = {:via, Registry, {reg2, :writer}}

      proxy2 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg2, :writer, :ok)
          proxy_kill_inside_before_commit_loop(writer2, nil, gui2)
        end)

      on_exit(fn ->
        if Process.alive?(proxy2), do: Process.exit(proxy2, :kill)
      end)

      st2 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via2)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ ":font_size"
      assert onb2.save_error =~ "could not be preserved"
      assert File.read!(config2) == original_cfg
      assert File.read!(gui2) == original_gui
    end

    test "compensate_diverged_pair parks and reports post-clear edits alongside pre-clear edits on shared target" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_a = Path.join(dir, "gui_a.exs")
      gui_link = Path.join(dir, "gui_settings.exs")

      original_config = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui_a = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"
      File.write!(config_path, original_config)
      File.write!(gui_a, original_gui_a)
      File.chmod!(config_path, 0o600)
      File.chmod!(gui_a, 0o600)
      File.ln_s!(gui_a, gui_link)

      writer =
        start_supervised!({Writer, name: nil, path: gui_link, debounce_ms: 10_000},
          id: :w_shared_post_clear
        )

      assert :ok = Writer.persist(writer, :font_size, 15)

      reg = :"onboarding_shared_post_clear_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg})
      via = {:via, Registry, {reg, :writer}}

      proxy =
        spawn(fn ->
          {:ok, _} = Registry.register(reg, :writer, :ok)

          proxy_real_writer_clear_loop(
            writer,
            fn -> :ok end,
            fn ->
              assert :ok = Writer.persist(writer, :tab_width, 8)
              File.rm!(gui_link)
              File.ln_s!(config_path, gui_link)
            end
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy), do: Process.exit(proxy, :kill)
      end)

      wizard_base = persistence_state()

      st =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_link
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via)

      assert %Onboarding{} = onb = current_onboarding(st)
      assert onb.save_error =~ "same target file"
      assert onb.save_error =~ ":font_size"
      assert onb.save_error =~ ":tab_width"
      assert File.read!(config_path) == original_config
      refute Writer.pending?(writer)

      # Repairing the symlink back to gui_a allows the parked post-clear :tab_width => 8 edit to flush.
      File.rm!(gui_link)
      File.ln_s!(gui_a, gui_link)
      assert :ok = Writer.flush(writer)
      assert File.read!(gui_a) =~ "set :tab_width, 8"
    end

    test "normal Finish, first-run Skip, and config rollback succeed with a running Loader" do
      # Case 1: Normal Finish with Loader.config_path() matching config1.
      dir1 = tmp_dir()
      cfg_home1 = Path.join(dir1, "minga")
      File.mkdir_p!(cfg_home1)
      File.chmod!(cfg_home1, 0o755)
      config1 = Path.join(cfg_home1, "config.exs")
      gui1 = Path.join(cfg_home1, "gui_settings.exs")
      File.write!(config1, "use Minga.Config\nset :theme, :catppuccin_latte\n")
      File.write!(gui1, "use Minga.Config\n\nset :theme, :catppuccin_frappe\nset :wrap, true\n")
      File.chmod!(config1, 0o600)
      File.chmod!(gui1, 0o600)

      base1 = persistence_state()
      loader1 = start_private_loader(dir1, base1.interaction.options_server)
      assert Loader.config_path(loader1) == config1
      writer1 = start_supervised!({Writer, name: nil, path: gui1, debounce_ms: 10_000}, id: :w_l1)

      st1 =
        OnboardingCommands.open(base1,
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1,
          loader_server: loader1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: writer1)

      assert current_onboarding(st1) == nil
      assert File.read!(config1) =~ "Elixir.Minga.Config.set(:theme, :astrodark)"
      assert File.read!(gui1) =~ "set :wrap, true"
      refute File.read!(gui1) =~ "set :theme"

      # Case 2: Config rollback when clear_options fails while Loader.config_path() matches config1.
      pre_rollback_cfg = File.read!(config1)
      File.chmod!(gui1, 0o400)
      on_exit(fn -> File.chmod(gui1, 0o600) end)

      st_rb =
        OnboardingCommands.open(base1,
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1,
          loader_server: loader1
        )
        |> OnboardingCommands.set_theme(:catppuccin_frappe)
        |> OnboardingCommands.finish(writer_server: writer1)

      assert %Onboarding{} = onb_rb = current_onboarding(st_rb)
      assert onb_rb.save_error =~ "permission denied"
      assert File.read!(config1) == pre_rollback_cfg

      # Case 3: First-run Skip when Loader.config_path() matches missing config2.
      dir2 = tmp_dir()
      cfg_home2 = Path.join(dir2, "minga")
      File.mkdir_p!(cfg_home2)
      File.chmod!(cfg_home2, 0o755)
      config2 = Path.join(cfg_home2, "config.exs")
      gui2 = Path.join(cfg_home2, "gui_settings.exs")

      base2 = persistence_state()
      loader2 = start_private_loader(dir2, base2.interaction.options_server)
      assert Loader.config_path(loader2) == config2

      st_skip =
        OnboardingCommands.open(base2,
          origin: :first_run,
          config_path: config2,
          gui_settings_path: gui2,
          loader_server: loader2
        )
        |> OnboardingCommands.skip()

      assert current_onboarding(st_skip) == nil
      assert File.exists?(config2)
      assert File.read!(config2) =~ "use Minga.Config"
    end

    test "Finish worker crash during Apply preserves config_saved? and Retry runs Apply-only" do
      ctx = start_editor("")
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path})
      test_pid = self()

      st =
        open_setup(state(ctx),
          steps: [:keys, :appearance, :ai],
          config_path: config_path,
          gui_settings_path: gui_path,
          probe_async?: false
        )
        |> OnboardingCommands.select_step(:ai)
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

      edited = File.read!(config_path) <> "# Edited after Save\n"
      File.write!(config_path, edited)

      assert {:handled, keyed_retry} = OnboardingInput.handle_key(st_down, 13, 0)
      keyed_ref = current_onboarding(keyed_retry).finish_ref

      assert_receive {:onboarding_finish_result, ^keyed_ref,
                      {:error, %{apply_outcome: :rejected}, reason}, nil}

      assert reason =~ "changed on disk after Setup saved it"
      assert File.read!(config_path) == edited
    end

    test "Settings edit accepted after Finish starts survives on both live Options and gui_settings.exs across restart" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      File.write!(config_path, "use Minga.Config\nset :theme, :catppuccin_latte\n")

      File.write!(
        gui_path,
        "use Minga.Config\n\nset :theme, :catppuccin_frappe\nset :font_size, 15\n"
      )

      File.chmod!(config_path, 0o600)
      File.chmod!(gui_path, 0o600)

      real_writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      test_pid = self()

      reg = :"onboarding_concurrent_settings_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg})
      via = {:via, Registry, {reg, :writer}}

      gate_proxy =
        spawn(fn ->
          {:ok, _} = Registry.register(reg, :writer, :ok)
          send(test_pid, {:registered, self()})
          proxy_paused_clear_after_preflight(test_pid, real_writer)
        end)

      assert_receive {:registered, ^gate_proxy}

      on_exit(fn ->
        if Process.alive?(gate_proxy), do: Process.exit(gate_proxy, :kill)
      end)

      ctx = start_editor("")
      opts = start_supervised!({Options, name: nil}, id: :concurrent_opts)

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        %{st | interaction: %{st.interaction | options_server: opts}}
        |> OnboardingCommands.open(
          origin: :setup,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.set_font_size(13)
      end)

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.finish(st, writer_server: via)
      end)

      assert_receive {:paused_before_clear, ^gate_proxy}

      # Simulate a Settings panel edit to :font_size accepted while Finish is in flight.
      {:ok, 17} = Options.set(opts, :font_size, 17)
      Options.mark_explicit(opts, :font_size)
      :ok = Writer.persist(real_writer, :font_size, 17)

      send(gate_proxy, :proceed_clear)
      await_onboarding_closed(ctx.editor)

      assert Options.get(opts, :font_size) == 17
      assert File.read!(config_path) =~ "Elixir.Minga.Config.set(:font_size, 13)"
      gui_disk = File.read!(gui_path)
      assert gui_disk =~ "set :font_size, 17"
      refute gui_disk =~ "set :theme"

      # Restarting Writer and loading config.exs + gui_settings.exs preserves font_size 17.
      restarted_writer =
        start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000},
          id: :restarted_concurrent_writer
        )

      assert :sys.get_state(restarted_writer).values[:font_size] == 17
    end

    test "restarting Writer between preflight_clear and clear_options refuses :writer_restarted, rolls back config, and preserves or reports edits" do
      dir = tmp_dir()
      wizard_base = persistence_state()
      original_cfg = "use Minga.Config\nset :theme, :catppuccin_latte\n"
      original_gui = "use Minga.Config\n\nset :theme, :catppuccin_latte\n"

      # Case 1: Replacement Writer runs on unchanged gui_settings.exs -> refuses clear, rolls back config, and replays :tab_width.
      config1 = Path.join(dir, "config_restart_1.exs")
      gui1 = Path.join(dir, "gui_restart_1.exs")
      File.write!(config1, original_cfg)
      File.write!(gui1, original_gui)
      File.chmod!(config1, 0o600)
      File.chmod!(gui1, 0o600)

      {:ok, writer1_a} = GenServer.start(Writer, path: gui1, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer1_a), do: GenServer.stop(writer1_a, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer1_a, :tab_width, 4)

      reg1 = :"onboarding_preflight_restart_replay_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg1})
      via1 = {:via, Registry, {reg1, :writer}}

      proxy1 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg1, :writer, :ok)
          proxy_restart_between_preflight_and_clear(writer1_a, reg1, gui1)
        end)

      on_exit(fn ->
        if Process.alive?(proxy1), do: Process.exit(proxy1, :kill)
      end)

      st1 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config1,
          gui_settings_path: gui1
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via1)

      assert %Onboarding{} = onb1 = current_onboarding(st1)
      assert onb1.save_error =~ "settings writer restarted"
      assert File.read!(config1) == original_cfg
      assert File.read!(gui1) == original_gui

      assert [{replacement1, _}] = Registry.lookup(reg1, :writer)
      assert Writer.pending?(replacement1)
      assert :ok = Writer.flush(replacement1)
      flushed1 = File.read!(gui1)
      assert flushed1 =~ "set :tab_width, 4"
      assert flushed1 =~ "set :theme, :catppuccin_latte"
      if Process.alive?(replacement1), do: GenServer.stop(replacement1, :normal, 1_000)

      # Case 2: No replacement Writer available after preflight -> :tab_width loss is reported explicitly.
      config2 = Path.join(dir, "config_restart_2.exs")
      gui2 = Path.join(dir, "gui_restart_2.exs")
      File.write!(config2, original_cfg)
      File.write!(gui2, original_gui)
      File.chmod!(config2, 0o600)
      File.chmod!(gui2, 0o600)

      {:ok, writer2} = GenServer.start(Writer, path: gui2, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer2), do: GenServer.stop(writer2, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer2, :tab_width, 4)

      reg2 = :"onboarding_preflight_restart_lost_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg2})
      via2 = {:via, Registry, {reg2, :writer}}

      proxy2 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg2, :writer, :ok)
          proxy_restart_between_preflight_and_clear(writer2, nil, gui2)
        end)

      on_exit(fn ->
        if Process.alive?(proxy2), do: Process.exit(proxy2, :kill)
      end)

      st2 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config2,
          gui_settings_path: gui2
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via2)

      assert %Onboarding{} = onb2 = current_onboarding(st2)
      assert onb2.save_error =~ ":tab_width"
      assert onb2.save_error =~ "could not be preserved"
      assert File.read!(config2) == original_cfg
      assert File.read!(gui2) == original_gui

      # Case 3: Post-preflight tab_width: 8 survives Writer restart (replaces preflight tab_width: 4).
      config3 = Path.join(dir, "config_restart_3.exs")
      gui3 = Path.join(dir, "gui_restart_3.exs")
      File.write!(config3, original_cfg)
      File.write!(gui3, original_gui)
      File.chmod!(config3, 0o600)
      File.chmod!(gui3, 0o600)

      {:ok, writer3_a} = GenServer.start(Writer, path: gui3, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer3_a), do: GenServer.stop(writer3_a, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer3_a, :tab_width, 4)

      reg3 = :"onboarding_post_preflight_restart_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg3})
      via3 = {:via, Registry, {reg3, :writer}}

      proxy3 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg3, :writer, :ok)

          proxy_restart_between_preflight_and_clear(
            writer3_a,
            reg3,
            gui3,
            fn w -> assert :ok = Writer.persist(w, :tab_width, 8) end
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy3), do: Process.exit(proxy3, :kill)
      end)

      st3 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config3,
          gui_settings_path: gui3
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via3)

      assert %Onboarding{} = onb3 = current_onboarding(st3)
      assert onb3.save_error =~ "settings writer restarted"
      assert File.read!(config3) == original_cfg
      assert File.read!(gui3) == original_gui

      assert [{replacement3, _}] = Registry.lookup(reg3, :writer)
      assert Writer.pending?(replacement3)
      assert :ok = Writer.flush(replacement3)
      flushed3 = File.read!(gui3)
      assert flushed3 =~ "set :tab_width, 8"
      refute flushed3 =~ "set :tab_width, 4"
      assert flushed3 =~ "set :theme, :catppuccin_latte"
      scope3 = :sys.get_state(replacement3).history_scope

      assert Minga.Config.WriterHistory.queued_edits(
               Minga.Config.WriterHistory.default_ledger(),
               scope3
             ) == %{}

      if Process.alive?(replacement3), do: GenServer.stop(replacement3, :normal, 1_000)

      # Case 4: Same post-preflight edit with no replacement Writer -> save_error names :tab_width as lost.
      config4 = Path.join(dir, "config_restart_4.exs")
      gui4 = Path.join(dir, "gui_restart_4.exs")
      File.write!(config4, original_cfg)
      File.write!(gui4, original_gui)
      File.chmod!(config4, 0o600)
      File.chmod!(gui4, 0o600)

      {:ok, writer4} = GenServer.start(Writer, path: gui4, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer4), do: GenServer.stop(writer4, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer4, :tab_width, 4)

      reg4 = :"onboarding_post_preflight_lost_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg4})
      via4 = {:via, Registry, {reg4, :writer}}

      proxy4 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg4, :writer, :ok)

          proxy_restart_between_preflight_and_clear(
            writer4,
            nil,
            gui4,
            fn w -> assert :ok = Writer.persist(w, :tab_width, 8) end
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy4), do: Process.exit(proxy4, :kill)
      end)

      st4 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config4,
          gui_settings_path: gui4
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(writer_server: via4)

      assert %Onboarding{} = onb4 = current_onboarding(st4)
      assert onb4.save_error =~ ":tab_width"
      assert onb4.save_error =~ "could not be preserved"
      assert File.read!(config4) == original_cfg
      assert File.read!(gui4) == original_gui

      # Case 5: Unavailable history ledger across Writer restart -> save_error names :tab_width as lost.
      config5 = Path.join(dir, "config_restart_5.exs")
      gui5 = Path.join(dir, "gui_restart_5.exs")
      File.write!(config5, original_cfg)
      File.write!(gui5, original_gui)
      File.chmod!(config5, 0o600)
      File.chmod!(gui5, 0o600)

      isolated_ledger = Minga.Config.WriterHistory.create_ledger()
      on_exit(fn -> Minga.Config.WriterHistory.delete_ledger(isolated_ledger) end)

      {:ok, writer5} =
        GenServer.start(Writer,
          path: gui5,
          debounce_ms: 10_000,
          history_ledger: isolated_ledger
        )

      on_exit(fn ->
        if Process.alive?(writer5), do: GenServer.stop(writer5, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer5, :tab_width, 4)

      reg5 = :"onboarding_post_preflight_no_history_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg5})
      via5 = {:via, Registry, {reg5, :writer}}

      proxy5 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg5, :writer, :ok)

          proxy_restart_between_preflight_and_clear(
            writer5,
            reg5,
            gui5,
            fn w ->
              assert :ok = Writer.persist(w, :tab_width, 8)
              Minga.Config.WriterHistory.delete_ledger(isolated_ledger)
            end,
            isolated_ledger
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy5), do: Process.exit(proxy5, :kill)
      end)

      st5 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config5,
          gui_settings_path: gui5
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: via5,
          config_write_opts: [history_ledger: isolated_ledger]
        )

      assert %Onboarding{} = onb5 = current_onboarding(st5)
      assert onb5.save_error =~ ":tab_width"
      assert onb5.save_error =~ "could not be preserved"
      assert File.read!(config5) == original_cfg
      assert File.read!(gui5) == original_gui

      assert [{replacement5, _}] = Registry.lookup(reg5, :writer)
      if Process.alive?(replacement5), do: GenServer.stop(replacement5, :normal, 1_000)

      # Case 6: Post-preflight config.exs failure + Writer restart preserves queued tab_width: 8.
      config6 = Path.join(dir, "config_restart_6.exs")
      gui6 = Path.join(dir, "gui_restart_6.exs")
      File.write!(config6, original_cfg)
      File.write!(gui6, original_gui)
      File.chmod!(config6, 0o600)
      File.chmod!(gui6, 0o600)

      {:ok, writer6_a} = GenServer.start(Writer, path: gui6, debounce_ms: 10_000)

      on_exit(fn ->
        if Process.alive?(writer6_a), do: GenServer.stop(writer6_a, :normal, 1_000)
      end)

      assert :ok = Writer.persist(writer6_a, :tab_width, 4)

      reg6 = :"onboarding_config_fail_restart_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg6})
      via6 = {:via, Registry, {reg6, :writer}}

      proxy6 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg6, :writer, :ok)

          receive do
            {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
              GenServer.reply(from, Writer.preflight_clear(writer6_a, names, expected_path))

            {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
              GenServer.reply(
                from,
                Writer.preflight_clear(writer6_a, names, expected_path, opts)
              )
          end

          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn ->
        if Process.alive?(proxy6), do: Process.exit(proxy6, :kill)
      end)

      st6 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config6,
          gui_settings_path: gui6
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: via6,
          config_write_opts: [
            before_commit: fn ->
              # Simulate post-preflight edit followed by Writer crash before config write commits.
              assert :ok = Writer.persist(writer6_a, :tab_width, 8)
              history_scope = :sys.get_state(writer6_a).history_scope
              w_ref = Process.monitor(writer6_a)
              p_ref = Process.monitor(proxy6)
              Process.exit(writer6_a, :kill)
              Process.exit(proxy6, :kill)

              receive do
                {:DOWN, ^w_ref, :process, ^writer6_a, _reason} -> :ok
              end

              receive do
                {:DOWN, ^p_ref, :process, ^proxy6, _reason} -> :ok
              end

              {:ok, _replacement} =
                GenServer.start(
                  Writer,
                  [path: gui6, debounce_ms: 10_000, history_scope: history_scope],
                  name: via6
                )

              {:error, :eacces}
            end
          ]
        )

      assert %Onboarding{} = onb6 = current_onboarding(st6)
      assert onb6.save_error =~ "permission denied"
      assert File.read!(config6) == original_cfg

      assert [{replacement6, _}] = Registry.lookup(reg6, :writer)
      assert Writer.pending?(replacement6)
      assert :ok = Writer.flush(replacement6)
      flushed6 = File.read!(gui6)
      assert flushed6 =~ "set :tab_width, 8"
      refute flushed6 =~ "set :tab_width, 4"
      if Process.alive?(replacement6), do: GenServer.stop(replacement6, :normal, 1_000)

      # Case 7: Empty pre_dirty_values + Writer restart + unavailable history surfaces uncertainty in save_error.
      config7 = Path.join(dir, "config_restart_7.exs")
      gui7 = Path.join(dir, "gui_restart_7.exs")
      File.write!(config7, original_cfg)
      File.write!(gui7, original_gui)
      File.chmod!(config7, 0o600)
      File.chmod!(gui7, 0o600)

      ledger7 = Minga.Config.WriterHistory.create_ledger()
      on_exit(fn -> Minga.Config.WriterHistory.delete_ledger(ledger7) end)

      {:ok, writer7} =
        GenServer.start(Writer, path: gui7, debounce_ms: 10_000, history_ledger: ledger7)

      on_exit(fn ->
        if Process.alive?(writer7), do: GenServer.stop(writer7, :normal, 1_000)
      end)

      reg7 = :"onboarding_empty_preflight_no_history_#{System.unique_integer([:positive])}"
      start_supervised!({Registry, keys: :unique, name: reg7})
      via7 = {:via, Registry, {reg7, :writer}}

      proxy7 =
        spawn(fn ->
          {:ok, _} = Registry.register(reg7, :writer, :ok)

          proxy_restart_between_preflight_and_clear(
            writer7,
            reg7,
            gui7,
            fn _w -> Minga.Config.WriterHistory.delete_ledger(ledger7) end,
            ledger7
          )
        end)

      on_exit(fn ->
        if Process.alive?(proxy7), do: Process.exit(proxy7, :kill)
      end)

      st7 =
        OnboardingCommands.open(wizard_base,
          origin: :setup,
          config_path: config7,
          gui_settings_path: gui7
        )
        |> OnboardingCommands.set_theme(:astrodark)
        |> OnboardingCommands.finish(
          writer_server: via7,
          config_write_opts: [history_ledger: ledger7]
        )

      assert %Onboarding{} = onb7 = current_onboarding(st7)
      assert onb7.save_error =~ "Could not verify whether pending Settings changes"
      assert onb7.save_error =~ "edit history across writer restart is unavailable"
      assert File.read!(config7) == original_cfg
      assert File.read!(gui7) == original_gui

      assert [{replacement7, _}] = Registry.lookup(reg7, :writer)
      if Process.alive?(replacement7), do: GenServer.stop(replacement7, :normal, 1_000)
    end
  end

  test "saved config.exs with cleared gui_settings.exs persists across a fresh BEAM process" do
    dir = tmp_dir()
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

    st =
      open_setup(persistence_state(),
        origin: :first_run,
        config_path: cfg_file,
        gui_settings_path: gui_file,
        steps: Onboarding.enabled_steps(:macos),
        loader_server: nil,
        route_registry: nil,
        credential_opts: [config_dir: dir],
        oauth_path: Path.join(dir, "oauth.json"),
        probe_async?: false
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
        live_mcp_mode_fun: fn -> :off end,
        restart_reason_fun: fn _src ->
          "Extension declarations changed; restart Minga to apply."
        end
      )

    assert current_onboarding(st).finish.apply_outcome == :saved_for_next_launch
    overlay = File.read!(gui_file)
    refute overlay =~ "catppuccin_latte"
    refute overlay =~ "agent_sandbox_enabled"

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
  end

  describe "first-run Home composer focus" do
    test "completing first-run setup with CUA focuses the Home composer for immediate typing" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      opts = start_supervised!({Options, name: nil})

      ctx =
        start_editor("",
          empty: true,
          options_server: opts,
          home: [place: :outside, git: nil],
          rendering: :disabled
        )

      refute state(ctx).workspace.launchpad.composer_focused?

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
      end)

      # Live preview during onboarding must not focus the Home composer before Finish commits.
      refute state(ctx).workspace.launchpad.composer_focused?

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.finish(st, writer_server: writer)
      end)

      await_onboarding_closed(ctx.editor)

      finished = state(ctx)
      assert current_onboarding(finished) == nil
      assert finished.interaction.editing_model == :cua
      assert finished.workspace.launchpad.composer_focused?

      send_keys_sync(ctx, "hello 1j")
      assert state(ctx).workspace.launchpad.composer_text == "hello 1j"
    end

    test "completing first-run setup with Vim leaves Home in list navigation with i available" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      writer = start_supervised!({Writer, name: nil, path: gui_path, debounce_ms: 10_000})
      opts = start_supervised!({Options, name: nil})

      ctx =
        start_editor("",
          empty: true,
          options_server: opts,
          home: [place: :outside, git: nil],
          rendering: :disabled
        )

      initial_focused_id = state(ctx).workspace.launchpad.focused_id
      refute state(ctx).workspace.launchpad.composer_focused?

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:vim)
        |> OnboardingCommands.finish(writer_server: writer)
      end)

      await_onboarding_closed(ctx.editor)

      finished = state(ctx)
      assert current_onboarding(finished) == nil
      assert finished.interaction.editing_model == :vim
      refute finished.workspace.launchpad.composer_focused?

      send_keys_sync(ctx, "j")
      after_j = state(ctx)
      refute after_j.workspace.launchpad.composer_focused?
      assert after_j.workspace.launchpad.composer_text == ""
      assert after_j.workspace.launchpad.focused_id != initial_focused_id

      send_keys_sync(ctx, "ihello")
      after_i = state(ctx)
      assert after_i.workspace.launchpad.composer_focused?
      assert after_i.workspace.launchpad.composer_text == "hello"
    end

    test "skipping or failing save after previewing CUA leaves Home in list navigation" do
      dir = tmp_dir()
      config_path = Path.join(dir, "config.exs")
      gui_path = Path.join(dir, "gui_settings.exs")
      opts = start_supervised!({Options, name: nil})
      gated_writer = start_gated_writer(self(), gui_path)

      ctx =
        start_editor("",
          empty: true,
          options_server: opts,
          home: [place: :outside, git: nil],
          rendering: :disabled
        )

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.open(st,
          origin: :first_run,
          config_path: config_path,
          gui_settings_path: gui_path
        )
        |> OnboardingCommands.set_editing_model(:cua)
        |> OnboardingCommands.finish(writer_server: gated_writer)
      end)

      assert_receive {:clear_options_called, ^gated_writer}
      send(gated_writer, {:reply_clear, {:error, :eacces}})

      await_onboarding_save_idle(ctx.editor)

      failed = state(ctx)
      assert %Onboarding{saving?: false, save_error: error} = current_onboarding(failed)
      assert error != ""
      refute failed.workspace.launchpad.composer_focused?

      Minga.Test.Call.replace_state(ctx.editor, fn st ->
        OnboardingCommands.skip(st)
      end)

      skipped = state(ctx)
      assert current_onboarding(skipped) == nil
      assert skipped.interaction.editing_model == :vim
      refute skipped.workspace.launchpad.composer_focused?
    end
  end

  defp state(ctx), do: Minga.Test.Call.state(ctx.editor)

  defp persistence_state do
    options = start_supervised!({Options, name: nil}, id: make_ref())

    %EditorState{
      workspace: %SessionState{},
      frontend: Frontend.new(rendering: :disabled),
      interaction: Interaction.new(options_server: options),
      appearance: Appearance.select_theme(%Appearance{}, Theme.get!(:catppuccin_frappe))
    }
  end

  defp start_private_loader(config_home, options) do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil}, id: make_ref())

    start_supervised!(
      {Loader,
       name: nil, config_home: config_home, options_server: options, keymap_server: keymap},
      id: make_ref()
    )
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
        reply_gated_preflight(from, gui_path)
        gated_writer_loop(test_pid, gui_path)

      {:"$gen_call", from, {:preflight_clear, _names, _expected_path, _opts}} ->
        reply_gated_preflight(from, gui_path)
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

  defp reply_gated_preflight(from, gui_path) do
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
  end

  defp proxy_inplace_edit_writer_loop(real_writer, gui_path, edited_gui) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_inplace_edit_writer_loop(real_writer, gui_path, edited_gui)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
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

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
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

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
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

      {:"$gen_call", from, {:sync_restored_overlay, clear_receipt, opts}} ->
        GenServer.reply(from, Writer.sync_restored_overlay(real_writer, clear_receipt, opts))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:disarm_if_shared_target, config_paths}} ->
        GenServer.reply(from, Writer.disarm_if_shared_target(real_writer, config_paths))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)

      {:"$gen_call", from, {:recover_uncommitted_edits, clear_intent, opts}} ->
        GenServer.reply(from, Writer.recover_uncommitted_edits(real_writer, clear_intent, opts))
        proxy_real_writer_clear_loop(real_writer, before_clear, after_clear)
    end
  end

  defp proxy_crash_on_restore_loop(real_writer, on_clear) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_crash_on_restore_loop(real_writer, on_clear)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_crash_on_restore_loop(real_writer, on_clear)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        result = Writer.clear_options(real_writer, names, opts)
        on_clear.()
        GenServer.reply(from, result)
        proxy_crash_on_restore_loop(real_writer, on_clear)

      {:"$gen_call", _from, {:restore_cleared_overlay, _clear_receipt, _opts}} ->
        Process.exit(self(), :kill)
    end
  end

  defp proxy_restart_on_restore_loop(reg_name, via_writer, real_writer1, gui_path, on_clear) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer1, names, expected_path))
        proxy_restart_on_restore_loop(reg_name, via_writer, real_writer1, gui_path, on_clear)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer1, names, expected_path, opts))
        proxy_restart_on_restore_loop(reg_name, via_writer, real_writer1, gui_path, on_clear)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        result = Writer.clear_options(real_writer1, names, opts)
        on_clear.()
        GenServer.reply(from, result)
        proxy_restart_on_restore_loop(reg_name, via_writer, real_writer1, gui_path, on_clear)

      {:"$gen_call", _from, {:restore_cleared_overlay, _clear_receipt, _opts}} ->
        :ok = Registry.unregister(reg_name, :writer)

        {:ok, _replacement} =
          GenServer.start(Writer, [path: gui_path, debounce_ms: 10_000], name: via_writer)

        Process.exit(self(), :kill)
    end
  end

  defp proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        result = Writer.clear_options(real_writer, names, opts)
        on_clear.()
        GenServer.reply(from, result)
        proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a)

      {:"$gen_call", from, {:restore_cleared_overlay, clear_receipt, opts}} ->
        :ok = Writer.restore_cleared_overlay_target(clear_receipt)

        spawn_simulated_participant(
          Keyword.get(opts, :commit_observer),
          fn -> :committed end
        )

        GenServer.reply(from, {:error, :write_outcome_unconfirmed})
        proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a)

      {:"$gen_call", from, {:sync_restored_overlay, clear_receipt, opts}} ->
        File.write!(gui_a, "# harmless post-restore edit\n" <> original_gui_a)
        GenServer.reply(from, Writer.sync_restored_overlay(real_writer, clear_receipt, opts))
        proxy_unconfirmed_restore_harmless_edit_loop(real_writer, on_clear, gui_a, original_gui_a)
    end
  end

  defp proxy_abort_after_intent_with_replacement(real_writer, reg_name, gui_path) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_abort_after_intent_with_replacement(real_writer, reg_name, gui_path)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_abort_after_intent_with_replacement(real_writer, reg_name, gui_path)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        observer = Keyword.get(opts, :commit_observer)
        state = :sys.get_state(real_writer)
        {:ok, target_info} = Writer.inspect_target(state.path)
        bytes = File.read!(target_info.target_path)
        stamp = Minga.Project.WriteTarget.regular_stamp(target_info.stat)
        hash = :crypto.hash(:sha256, bytes)

        intent = %{
          requested_path: state.path,
          target_info: target_info,
          bytes: "use Minga.Config\n\nset :wrap, true\n",
          content_hash: hash,
          mode: Bitwise.band(target_info.stat.mode, 0o7777),
          staged_identity: nil,
          pre_exists?: true,
          pre_original_bytes: bytes,
          pre_stamp: stamp,
          pre_content_hash: hash,
          pre_dirty_values: state.dirty_values,
          pre_pending_options: state.pending_options,
          clear_seq: System.unique_integer([:monotonic, :positive]),
          writer_instance: state.writer_instance,
          history_epoch: Minga.Config.WriterHistory.epoch_or_nil(state.history_ledger),
          history_scope: state.history_scope
        }

        _ = names
        send_clear_intent_to_observer(observer, intent)
        ref = Process.monitor(real_writer)
        Process.exit(real_writer, :kill)

        receive do
          {:DOWN, ^ref, :process, ^real_writer, _reason} -> :ok
        end

        Registry.unregister(reg_name, :writer)

        {:ok, _replacement} =
          GenServer.start(
            Writer,
            [path: gui_path, debounce_ms: 10_000, history_scope: state.history_scope],
            name: {:via, Registry, {reg_name, :writer}}
          )

        spawn_simulated_participant(observer, fn -> :aborted end)
        Process.exit(self(), :kill)
    end
  end

  defp proxy_abort_after_intent_without_replacement(real_writer) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_abort_after_intent_without_replacement(real_writer)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_abort_after_intent_without_replacement(real_writer)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        observer = Keyword.get(opts, :commit_observer)
        state = :sys.get_state(real_writer)
        {:ok, target_info} = Writer.inspect_target(state.path)
        bytes = File.read!(target_info.target_path)
        stamp = Minga.Project.WriteTarget.regular_stamp(target_info.stat)
        hash = :crypto.hash(:sha256, bytes)

        intent = %{
          requested_path: state.path,
          target_info: target_info,
          bytes: "use Minga.Config\n\nset :wrap, true\n",
          content_hash: hash,
          mode: Bitwise.band(target_info.stat.mode, 0o7777),
          staged_identity: nil,
          pre_exists?: true,
          pre_original_bytes: bytes,
          pre_stamp: stamp,
          pre_content_hash: hash,
          pre_dirty_values: state.dirty_values,
          pre_pending_options: state.pending_options,
          clear_seq: System.unique_integer([:monotonic, :positive]),
          writer_instance: state.writer_instance,
          history_epoch: Minga.Config.WriterHistory.epoch_or_nil(state.history_ledger),
          history_scope: state.history_scope
        }

        _ = names
        send_clear_intent_to_observer(observer, intent)
        ref = Process.monitor(real_writer)
        Process.exit(real_writer, :kill)

        receive do
          {:DOWN, ^ref, :process, ^real_writer, _reason} -> :ok
        end

        spawn_simulated_participant(observer, fn -> :aborted end)
        Process.exit(self(), :kill)
    end
  end

  defp send_clear_intent_to_observer({pid, token}, intent) when is_pid(pid) do
    send(pid, {:clear_intent, token, intent})
    :ok
  end

  defp send_clear_intent_to_observer(_other, _intent), do: :ok

  defp proxy_kill_inside_before_commit_loop(real_writer, reg_name, gui_path) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_kill_inside_before_commit_loop(real_writer, reg_name, gui_path)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_kill_inside_before_commit_loop(real_writer, reg_name, gui_path)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        observer = Keyword.get(opts, :commit_observer)
        proxy_token = make_ref()
        history_scope = :sys.get_state(real_writer).history_scope
        test_pid = self()

        inner_opts =
          opts
          |> Keyword.put(:commit_observer, {test_pid, proxy_token})
          |> Keyword.put(:before_commit, fn ->
            ref = Process.monitor(real_writer)
            Process.exit(real_writer, :kill)

            receive do
              {:DOWN, ^ref, :process, ^real_writer, _reason} -> :ok
            end

            {:error, :aborted_in_before_commit}
          end)

        _result = Writer.clear_options(real_writer, names, inner_opts)
        forward_proxy_pre_clear_edits(proxy_token, observer)
        flush_proxy_observer(proxy_token)

        if reg_name != nil do
          Registry.unregister(reg_name, :writer)

          {:ok, _replacement} =
            GenServer.start(
              Writer,
              [path: gui_path, debounce_ms: 10_000, history_scope: history_scope],
              name: {:via, Registry, {reg_name, :writer}}
            )
        end

        spawn_simulated_participant(observer, fn -> :aborted end)
        Process.exit(self(), :kill)
    end
  end

  defp forward_proxy_pre_clear_edits(proxy_token, {caller_pid, caller_token}) do
    receive do
      {:pre_clear_edits, ^proxy_token, pre_clear_edits} ->
        send(caller_pid, {:pre_clear_edits, caller_token, pre_clear_edits})
    after
      0 -> :ok
    end
  end

  defp forward_proxy_pre_clear_edits(_proxy_token, _observer), do: :ok

  defp proxy_crash_committed_clear_loop(real_writer, after_commit, forward_receipt? \\ false) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_crash_committed_clear_loop(real_writer, after_commit, forward_receipt?)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_crash_committed_clear_loop(real_writer, after_commit, forward_receipt?)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        observer = Keyword.get(opts, :commit_observer)
        proxy_token = make_ref()
        inner_opts = Keyword.put(opts, :commit_observer, {self(), proxy_token})
        :ok = Writer.clear_options(real_writer, names, inner_opts)
        forward_proxy_staged_identity(proxy_token, observer)
        forward_proxy_clear_intent(proxy_token, observer)

        if forward_receipt? do
          forward_proxy_clear_receipt(proxy_token, observer)
        end

        flush_proxy_observer(proxy_token)
        after_commit.()
        spawn_simulated_participant(observer, fn -> :committed end)
        Process.exit(self(), :kill)
    end
  end

  defp proxy_queue_then_crash_clear_loop(real_writer, before_clear, after_commit) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_queue_then_crash_clear_loop(real_writer, before_clear, after_commit)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_queue_then_crash_clear_loop(real_writer, before_clear, after_commit)

      {:"$gen_call", _from, {:clear_options, names, opts}} ->
        before_clear.()
        observer = Keyword.get(opts, :commit_observer)
        proxy_token = make_ref()
        inner_opts = Keyword.put(opts, :commit_observer, {self(), proxy_token})
        :ok = Writer.clear_options(real_writer, names, inner_opts)
        forward_proxy_staged_identity(proxy_token, observer)
        forward_proxy_clear_intent(proxy_token, observer)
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

  defp forward_proxy_clear_intent(proxy_token, {caller_pid, caller_token}) do
    receive do
      {:clear_intent, ^proxy_token, clear_intent} ->
        send(caller_pid, {:clear_intent, caller_token, clear_intent})
    after
      0 -> :ok
    end
  end

  defp forward_proxy_clear_intent(_proxy_token, _observer), do: :ok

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
      {:clear_intent, ^proxy_token, _intent} -> flush_proxy_observer(proxy_token)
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

  defp await_onboarding_save_idle(editor) do
    scheduler = Minga.Test.Call.state(editor).effect_scheduler

    if MingaEditor.EffectScheduler.active?(scheduler, MingaEditor.Effects.OnboardingSave) do
      _ = :sys.get_state(scheduler)
      _ = :sys.get_state(editor)
      await_onboarding_save_idle(editor)
    else
      _ = :sys.get_state(editor)
      :ok
    end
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

  defp handle_proxy_a_after_preflight(from, real_writer_a, names, expected_path, preflight_opts) do
    external_cleared =
      "# Generated by Minga's native Settings UI. Do not edit by hand unless Minga is closed.\nuse Minga.Config\n\nset :wrap, true\n"

    GenServer.reply(
      from,
      Writer.preflight_clear(real_writer_a, names, expected_path, preflight_opts)
    )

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

        if match?({_pid, _token}, Keyword.get(opts, :commit_observer)) do
          {caller_pid, caller_token} = Keyword.get(opts, :commit_observer)
          send(caller_pid, {:staged_identity, caller_token, {0, 0, 999_999_999, :regular}})
        end

        spawn_simulated_participant(
          Keyword.get(opts, :commit_observer),
          fn -> {:unconfirmed, :worker_lost} end
        )

        GenServer.reply(from2, {:error, :write_outcome_unconfirmed})
    end
  end

  defp proxy_paused_clear_after_preflight(test_pid, real_writer) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        proxy_paused_clear_after_preflight(test_pid, real_writer)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        proxy_paused_clear_after_preflight(test_pid, real_writer)

      {:"$gen_call", from, {:clear_options, names, opts}} ->
        send(test_pid, {:paused_before_clear, self()})

        receive do
          :proceed_clear ->
            GenServer.reply(from, Writer.clear_options(real_writer, names, opts))
        end

      {:"$gen_call", from, {:reconcile_cleared_options, names, preflight}} ->
        GenServer.reply(from, Writer.reconcile_cleared_options(real_writer, names, preflight))
        proxy_paused_clear_after_preflight(test_pid, real_writer)
    end
  end

  defp proxy_restart_between_preflight_and_clear(
         real_writer,
         reg_name,
         gui_path,
         after_preflight \\ fn _writer -> :ok end,
         ledger \\ nil
       ) do
    receive do
      {:"$gen_call", from, {:preflight_clear, names, expected_path}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path))
        await_clear_and_restart(real_writer, reg_name, gui_path, after_preflight, ledger)

      {:"$gen_call", from, {:preflight_clear, names, expected_path, opts}} ->
        GenServer.reply(from, Writer.preflight_clear(real_writer, names, expected_path, opts))
        await_clear_and_restart(real_writer, reg_name, gui_path, after_preflight, ledger)
    end
  end

  defp await_clear_and_restart(real_writer, reg_name, gui_path, after_preflight, ledger) do
    receive do
      {:"$gen_call", from, {:clear_options, names, opts}} ->
        writer_state = :sys.get_state(real_writer)
        history_scope = writer_state.history_scope
        history_ledger = ledger || writer_state.history_ledger
        after_preflight.(real_writer)

        ref = Process.monitor(real_writer)
        Process.exit(real_writer, :kill)

        receive do
          {:DOWN, ^ref, :process, ^real_writer, _reason} -> :ok
        end

        if reg_name != nil do
          Registry.unregister(reg_name, :writer)

          {:ok, replacement} =
            GenServer.start(
              Writer,
              [
                path: gui_path,
                debounce_ms: 10_000,
                history_scope: history_scope,
                history_ledger: history_ledger
              ],
              name: {:via, Registry, {reg_name, :writer}}
            )

          GenServer.reply(from, Writer.clear_options(replacement, names, opts))
        else
          Process.exit(self(), :kill)
        end
    end
  end
end
