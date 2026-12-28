defmodule MingaEditor.Integration.DescribeFunctionTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Command.Registry
  alias Minga.Test.Call
  alias MingaEditor.PickerUI
  alias MingaEditor.State.Picker.ActivationOffer

  @content_ids ["Minga.API.content/0", "Minga.API.content/1"]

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

  test "mouse activation keeps both content rows distinct across refreshes and opens one page" do
    pages =
      for id <- @content_ids do
        ctx = start_editor("source")
        send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
        send_gui_action_sync(ctx, {:which_key_press, "SPC", ?h, 0})
        send_gui_action_sync(ctx, {:which_key_press, "SPC h", ?f, 0})
        enter_query(ctx, "Minga.API.content/")

        {generation, ids} = content_offers(ctx)
        assert [first, second] = Enum.map(@content_ids, &Map.fetch!(ids, &1))
        assert first != second

        timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

        for _ <- 1..2 do
          Call.replace_state(ctx.editor, &PickerUI.refresh_items/1)
          assert content_offers(ctx) == {generation, ids}
        end

        send_gui_action_sync(ctx, {:picker_item_activate, generation, Map.fetch!(ids, id)})
        refute picker_open?(ctx)
        active_content(ctx)
      end

    assert [page, page] = pages
    assert page =~ "# Minga.API.content/1"
    assert page =~ "{:ok, text}"
    assert page =~ "{:error, :no_buffer}"
  end

  defp enter_query(ctx, query) do
    generation = modal_picker!(ctx).picker_ui.query_generation
    send_gui_action_sync(ctx, {:picker_query_changed, generation, 1, query})
    assert modal_picker!(ctx).picker_ui.picker.query == query
  end

  defp content_offers(ctx) do
    offer = modal_picker!(ctx).picker_ui.activation_offer

    ids =
      for {activation_id, _index, %{id: {:reference, id}}} <- ActivationOffer.offered_items(offer),
          id in @content_ids,
          into: %{} do
        {id, activation_id}
      end

    {offer.generation, ids}
  end
end
