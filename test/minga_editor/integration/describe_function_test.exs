defmodule MingaEditor.Integration.DescribeFunctionTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Command.Registry

  test "SPC h f opens the command example as read-only Help without registering it" do
    name = __MODULE__.CommandRegistry
    start_supervised!({Registry, name: name})
    ctx = start_editor("source", command_registry: name)
    commands = Registry.all(name)

    send_keys_sync(ctx, "<SPC>hf")
    enter_query(ctx, "Minga.Config.command/3")
    send_keys_sync(ctx, "<CR>")

    assert active_content(ctx) =~ "# Minga.Config.command/3"
    assert active_content(ctx) =~ "Supported macro for `config.exs`."
    assert active_content(ctx) =~ "command :count_nonblank"
    assert Buffer.read_only?(active_window_buffer(ctx))
    assert Registry.all(name) == commands
    assert Registry.lookup(name, :count_nonblank) == :error
  end

  defp enter_query(ctx, query) do
    generation = modal_picker!(ctx).picker_ui.query_generation
    send_gui_action_sync(ctx, {:picker_query_changed, generation, 1, query})
    assert modal_picker!(ctx).picker_ui.picker.query == query
  end
end
