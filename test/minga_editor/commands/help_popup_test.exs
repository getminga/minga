defmodule MingaEditor.Commands.HelpPopupTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Command.Registry
  alias Minga.Config.Options
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker

  test "another Help page reuses the split and close returns to the exact originating pane" do
    ctx = start_editor("first pane")
    send_ex_sync(ctx, "vsplit")
    send_ex_sync(ctx, "enew")
    send_keys_sync(ctx, "ione<CR>two<Esc>")
    origin = active_window_buffer(ctx)
    panes = window_count(ctx)
    {_, origin_col, origin_width, _} = origin_area = pane_area(ctx)
    origin_cursor = Minga.Buffer.cursor(origin)

    send_ex_sync(ctx, "checkhealth terminal")
    assert active_content(ctx) =~ "This is not a terminal."
    help = active_window_buffer(ctx)
    assert help != origin
    assert window_count(ctx) == panes + 1
    assert {_, ^origin_col, ^origin_width, _} = pane_area(ctx)

    send_keys_sync(ctx, "G<SPC>wk")
    assert active_window_buffer(ctx) == origin
    assert Minga.Buffer.cursor(origin) == origin_cursor

    send_ex_sync(ctx, "checkhealth")
    assert active_content(ctx) =~ "Health pages"
    assert active_window_buffer(ctx) == help
    assert window_count(ctx) == panes + 1
    assert Minga.Buffer.cursor(help) == {0, 0}

    send_keys_sync(ctx, "<SPC>bd")
    assert active_window_buffer(ctx) == origin
    assert window_count(ctx) == panes
    assert pane_area(ctx) == origin_area
    assert Minga.Buffer.cursor(origin) == origin_cursor
  end

  test "a pending motion and a visual selection keep their keys before Help closes" do
    ctx = start_editor("first pane")
    send_ex_sync(ctx, "checkhealth terminal")
    help = active_window_buffer(ctx)

    send_keys_sync(ctx, "fq")
    assert active_window_buffer(ctx) == help
    send_keys_sync(ctx, "2<Esc>")
    assert active_window_buffer(ctx) == help
    send_keys_sync(ctx, "v<Esc>")
    assert active_window_buffer(ctx) == help
    assert editor_mode(ctx) == :normal

    send_keys_sync(ctx, "<Esc>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == "first pane"
  end

  test "q stops a recording before it closes Help" do
    ctx = start_editor("first pane")
    send_keys_sync(ctx, "qa")
    send_ex_sync(ctx, "checkhealth terminal")
    help = active_window_buffer(ctx)

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == help

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
  end

  test "typing the final character of an exact alias selects its Help above a competing option" do
    options_server = start_supervised!({Options, name: nil})
    ctx = start_editor("unsaved buffer contents", options_server: options_server)

    assert :ok =
             Options.register_extension_schema(
               options_server,
               :apropos_fixture,
               [
                 {:direct_match, :boolean, false, "Minga.API.content/0"},
                 {:other_match, :boolean, false, "Minga.API.content/0 used by a custom command"}
               ],
               []
             )

    send_keys_sync(ctx, "<SPC>haMinga.API.content/")
    partial = picker_state(ctx)
    assert partial.selected == 0
    assert partial.query == "Minga.API.content/"

    competing_id = {:option, {:extension, :apropos_fixture, :other_match}}
    competing_index = Enum.find_index(partial.filtered, &(&1.id == competing_id))
    assert is_integer(competing_index) and competing_index > 0

    send_keys_sync(ctx, String.duplicate("<C-j>", competing_index))
    assert Picker.selected_id(picker_state(ctx)) == competing_id

    send_keys_sync(ctx, "0")
    picker = picker_state(ctx)
    expected = {:reference, "Minga.API.content/1"}
    assert picker.selected == 0

    assert [^expected, {:option, {:extension, :apropos_fixture, :direct_match}} | _] =
             Enum.map(Picker.all_matches(picker), & &1.id)

    send_keys_sync(ctx, "<CR>")

    assert String.starts_with?(active_content(ctx), "# Minga.API.content/1\n")
    assert buffer_content(ctx) == "unsaved buffer contents"

    assert Options.get_extension_option_for_filetype(
             options_server,
             :apropos_fixture,
             :other_match,
             nil
           ) == false
  end

  test "an explicit editor command opens command Help above inferred API matches" do
    ctx = start_editor("unsaved")
    send_keys_sync(ctx, "<SPC>ha:sav")
    send_keys_sync(ctx, "<C-j>")
    assert picker_state(ctx).selected > 0
    send_keys_sync(ctx, "e")

    picker = picker_state(ctx)
    command = {:command, "command:save"}
    assert Picker.selected_id(picker) == command
    assert [%{id: ^command} | other] = Picker.all_matches(picker)
    assert Enum.any?(other, &(&1.id == {:reference, "Minga.API.save/1"}))

    send_keys_sync(ctx, "<CR>")

    assert String.starts_with?(active_content(ctx), "# Command: save\n")
    assert buffer_content(ctx) == "unsaved"
  end

  test "native query edits offer the ambiguous operations in order and a click opens the unselected extension" do
    ctx = start_editor("unchanged")
    send_keys_sync(ctx, "<SPC>ha")
    %{picker_ui: opening} = modal_picker!(ctx)
    generation = opening.query_generation

    send_gui_action_sync(ctx, {:picker_query_changed, generation, 1, "comman"})
    assert picker_state(ctx).query == "comman"
    send_gui_action_sync(ctx, {:picker_query_changed, generation, 2, "command"})
    %{picker_ui: current} = modal_picker!(ctx)
    assert current.acknowledged_query_edit_seq == 2

    config = "Minga.Config.command/3"
    config_options = "Minga.Config.command/4"
    extension = "Minga.Extension.Editor.command/3"

    assert [
             {_first_id, 0, %{id: {:reference, ^config}, status: %{text: "Config"}}},
             {_second_id, 1, %{id: {:reference, ^config_options}, status: %{text: "Config"}}},
             {activation_id, 2, %{id: {:reference, ^extension}, status: %{text: "Extension"}}}
             | _legacy_or_other_operations
           ] = current.activation_offer.items

    assert current.picker.selected == 0
    assert Registry.lookup(Registry, :org_cycle_todo) == :error

    send_gui_action_sync(ctx, %Target{
      surface: :picker,
      intent: :activate_item,
      generation: current.activation_offer.generation,
      item_id: <<activation_id::32>>
    })

    assert String.starts_with?(active_content(ctx), "# #{extension}\n")
    assert active_content(ctx) =~ "Restart Minga to install or change extension code"
    assert buffer_content(ctx) == "unchanged"
    assert Registry.lookup(Registry, :org_cycle_todo) == :error
  end

  defp pane_area(ctx) do
    state = editor_state(ctx)

    %{total: area} =
      state |> MingaEditor.Layout.get() |> MingaEditor.Layout.active_window_layout(state)

    area
  end
end
