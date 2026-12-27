defmodule MingaEditor.Commands.ExtensionsTest do
  use ExUnit.Case, async: true

  alias Minga.Command.Registry
  alias Minga.Mode.ExtensionConfirmState
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Extensions
  alias MingaEditor.RenderPipeline.TestHelpers

  test "obsolete zero-arg extension confirmation commands are not registered in the palette" do
    state = TestHelpers.base_state()

    assert Registry.lookup(state.interaction.command_registry, :apply_extension_updates) == :error

    assert Registry.lookup(state.interaction.command_registry, :extension_confirm_details) ==
             :error

    refute function_exported?(Extensions, :apply_updates, 1)
  end

  test "invoking extension confirmation commands from normal mode is a safe no-op" do
    state = TestHelpers.base_state()

    assert Commands.execute(state, :apply_extension_updates) == state
    assert Commands.execute(state, :extension_confirm_details) == state
  end

  test "explicit ExtensionConfirmState updates execute without crashing" do
    state = TestHelpers.base_state()
    ms = %ExtensionConfirmState{updates: [%{name: :demo, source: :git}], accepted: []}

    updated = Commands.execute(state, {:apply_extension_updates, ms})

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(updated) ==
             "Applying extension updates..."
  end

  test ":extension_update opens the Extensions drawer instead of a legacy picker" do
    state = TestHelpers.base_state()

    updated = Commands.execute(state, :extension_update)

    assert MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow.focused?(updated)
  end
end
