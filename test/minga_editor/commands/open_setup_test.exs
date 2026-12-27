defmodule MingaEditor.Commands.OpenSetupTest do
  @moduledoc false

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Options
  alias Minga.Keymap.Defaults
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.Onboarding

  @moduletag :tmp_dir

  test "registers :open_setup in Command.Registry and binds SPC h s under Help" do
    assert {:ok,
            %Command{name: :open_setup, description: "Open setup guide", requires_buffer: false}} =
             CommandRegistry.lookup(CommandRegistry, :open_setup)

    assert Enum.any?(Defaults.all_bindings(), fn
             {[{?h, 0}, {?s, 0}], :open_setup, "Open setup guide"} -> true
             _other -> false
           end)
  end

  test "SPC h s and :open_setup open the onboarding wizard with origin :setup" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>hs")
    assert %Onboarding{origin: :setup} = current_onboarding(editor_state(ctx))

    ctx2 = start_editor("world")
    opened = Commands.execute(editor_state(ctx2), :open_setup)
    assert %Onboarding{origin: :setup} = current_onboarding(opened)

    ctx3 = start_editor("ex")
    opened_ex = Commands.execute(editor_state(ctx3), {:execute_ex_command, {:setup, []}})
    assert %Onboarding{origin: :setup} = current_onboarding(opened_ex)
  end

  test "GUI execute_command open_setup opens setup in both Vim and CUA editing models" do
    ctx = start_editor("vim")
    opened = GuiActionHandler.dispatch(editor_state(ctx), {:execute_command, "open_setup"})
    assert %Onboarding{origin: :setup} = current_onboarding(opened)

    cua_ctx = start_editor("cua")
    cua_state = editor_state(cua_ctx)
    assert {:ok, :cua} = Options.set(cua_state.interaction.options_server, :editing_model, :cua)
    cua_opened = GuiActionHandler.dispatch(cua_state, {:execute_command, "open_setup"})
    assert %Onboarding{origin: :setup} = current_onboarding(cua_opened)
  end

  test "reopening setup with an existing config.exs hydrates managed settings and leaves disk untouched on cancel",
       %{tmp_dir: root} do
    config_path = Path.join(root, "config.exs")
    gui_settings_path = Path.join(root, "gui_settings.exs")

    original = """
    use Minga.Config

    # Hand-written setting outside the managed block.
    set :tab_width, 4

    # BEGIN minga onboarding (managed by :setup)
    Elixir.Minga.Config.set(:mcp_server, :read_only)
    # END minga onboarding
    """

    File.write!(config_path, original)
    ctx = start_editor("hello")
    st = editor_state(ctx)

    assert {:ok, :catppuccin_latte} =
             Options.set(st.interaction.options_server, :theme, :catppuccin_latte)

    opened =
      OnboardingCommands.open(st,
        origin: :setup,
        config_path: config_path,
        gui_settings_path: gui_settings_path
      )

    assert %Onboarding{
             origin: :setup,
             theme: :catppuccin_latte,
             integrations: %{saved_wizard_mcp_mode: :read_only, mcp_mode: :read_only}
           } = current_onboarding(opened)

    cancelled = OnboardingCommands.cancel(opened)
    assert current_onboarding(cancelled) == nil
    assert File.read!(config_path) == original
    refute File.exists?(gui_settings_path)
  end

  defp current_onboarding(%{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
       }),
       do: onb

  defp current_onboarding(_state), do: nil
end
