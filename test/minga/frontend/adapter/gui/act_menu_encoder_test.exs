defmodule Minga.Frontend.Adapter.GUI.ActMenuEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.ActMenuEncoder
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.ActMenu
  alias Minga.RenderModel.UI.ActMenu.Row

  @opcode Opcodes.gui_act_menu()

  defp menu(fields) do
    struct!(
      %ActMenu{
        id: 4_294_967_300,
        title: "Minga’s changes",
        role: :minga,
        anchor: :caret,
        query: "Reject",
        selected: nil,
        lead: [],
        rows: [
          %Row{
            id: 17,
            key: "n",
            label: "Reject 2 changes",
            hint: "SPC a d",
            detail: "Undoes Minga’s edits.",
            section: "This change",
            destructive?: true
          }
        ]
      },
      fields
    )
  end

  # visible, offer_id, role, bound_keys, anchor_row, anchor_column, selected
  defp header(command) do
    <<@opcode, length::32, payload::binary-size(length)>> = command

    <<visible::8, offer::64, role::8, bound_keys::8, row::16, column::16, selected::16,
      _rest::binary>> = payload

    {visible, offer, role, bound_keys, row, column, selected}
  end

  test "a caret anchor puts 0xFFFE in both fields and a visible unbound menu sends bound_keys 0" do
    {command, _caches} = ActMenuEncoder.encode(menu(anchor: :caret), Caches.new())
    assert {1, 4_294_967_300, 1, 0, 0xFFFE, 0xFFFE, 0} = header(command)
  end

  test "no anchor centers the menu with 0xFFFF in both fields" do
    {command, _caches} = ActMenuEncoder.encode(menu(anchor: nil), Caches.new())
    assert {1, _offer, _role, 0, 0xFFFF, 0xFFFF, _selected} = header(command)
  end

  test "a grid anchor is sent as given and a bound menu sends bound_keys 1" do
    {command, _caches} =
      ActMenuEncoder.encode(menu(anchor: {4, 17}, bound_keys?: true, selected: 17), Caches.new())

    assert {1, _offer, _role, 1, 4, 17, 17} = header(command)
  end

  test "hiding a shown menu sends visible 0, and hiding again sends nothing" do
    {_shown, caches} = ActMenuEncoder.encode(menu([]), Caches.new())
    {hidden, caches} = ActMenuEncoder.encode(:hidden, caches)
    assert <<@opcode, 1::32, 0>> = hidden
    assert {nil, _caches} = ActMenuEncoder.encode(:hidden, caches)
  end
end
