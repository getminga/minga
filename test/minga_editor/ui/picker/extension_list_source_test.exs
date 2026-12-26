defmodule MingaEditor.UI.Picker.ExtensionListSourceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Extension.Registry
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker

  test "empty installed list opens the same read-only documentation by Return and pointer" do
    registry = start_supervised!({Registry, name: nil})
    ctx = start_editor("prior surface", extension_registry: registry)
    send_keys_sync(ctx, "<SPC>hel")
    assert Picker.selected_item(picker_state(ctx)).label == "Browse documented extensions"

    send_keys_sync(ctx, "j")
    assert Picker.selected_item(picker_state(ctx)).label == "Open your config"
    send_keys_sync(ctx, "k<Esc>")
    refute picker_open?(ctx)
    assert active_window_buffer(ctx) == ctx.buffer

    send_keys_sync(ctx, "<SPC>hel<CR>")
    refute picker_open?(ctx)
    help = active_window_buffer(ctx)
    assert Buffer.buffer_name(help) == "*Help*"
    assert Buffer.read_only?(help)
    content = Buffer.content(help)
    assert content =~ "documented examples of optional extensions"
    assert content =~ "not a list of your installed extensions or a live package catalogue"
    assert content =~ "~/.config/minga/config.exs"
    assert content =~ "restart Minga"
    assert content =~ "extension :minga_adversarial, git:"
    assert content =~ "extension :minga_knowledge_graph, git:"
    refute content =~ "extension :minga_ghost_cursors"
    assert content =~ "extension :minga_git_extended, git:"
    assert content =~ "## Loading extensions"
    assert content =~ "local paths, git repositories, and Hex packages"
    refute content =~ "extension :minga_todo"
    refute content =~ "extension :minga_snippets"
    refute content =~ "extension :minga_tools"
    refute content =~ "extension :minga_org,"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
    send_keys_sync(ctx, "<SPC>hel")
    offer = modal_picker!(ctx).picker_ui.activation_offer

    {activation_id, _, _} =
      Enum.find(ActivationOffer.offered_items(offer), fn {_, _, item} ->
        item.label == "Browse documented extensions"
      end)

    send_gui_action_sync(ctx, {:picker_item_activate, offer.generation, activation_id})
    refute picker_open?(ctx)
    assert Buffer.content(active_window_buffer(ctx)) == content
    assert Buffer.read_only?(active_window_buffer(ctx))
  end
end
