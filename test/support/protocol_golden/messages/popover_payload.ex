defmodule Minga.Test.ProtocolGolden.Messages.PopoverPayload do
  @moduledoc "Checks the reserved extension-panel footer payload against both existing outbound forms."

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Protocol.Encode
  alias Minga.Protocol.EncodingError
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema
  alias MingaEditor.Frontend.Protocol

  @surface 131
  @offer 0x1_0000_0017
  @row 42
  @aux 0x1_0000_0007
  @payload "cafe\u0301 λ"

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    card = %{
      surface_id: @surface,
      card_id: 17,
      offer: @offer,
      placement: 4,
      size_hint: 1,
      extent_kind: 0,
      extent_value: 0,
      anchor_row: 0,
      anchor_col: 0,
      focused: 1,
      flags: 0x81,
      scroll_offset: 0,
      title: "Panel",
      subtitle: "",
      badge: "",
      actions: [
        control("refresh", "r"),
        control("apply", "a"),
        control("clear", "c"),
        control("", "")
      ],
      blocks: [],
      chrome_anchor: 0,
      payload_actions: [
        %{action_index: 1, row_id: @row, aux_id: @aux, payload: @payload},
        %{action_index: 2, row_id: 0, aux_id: 0, payload: ""}
      ]
    }

    fixture = inbound("extension_panel_payload_actions", card)
    check_payload_limits!(card)
    [fixture]
  end

  @spec outbound_fixtures() :: [Messages.fixture()]
  def outbound_fixtures do
    {:error, :malformed} = Protocol.decode_event(<<0x07, 0x89, @surface, @offer::64, 0, 0::64>>)

    {:error, :malformed} =
      Protocol.decode_event(<<0x07, 0x8A, @surface, @offer::64, 0, 0::64, 0::64, 0::16>>)

    [
      Messages.gui_action(
        "surface_action",
        "extension_panel_undeclared",
        record(
          surface_id: u8(@surface),
          offer: u64(@offer),
          action_id: str8("refresh"),
          row_id: u64(0)
        ),
        &Protocol.decode_event/1,
        {:ok, {:gui_action, {:surface_action, @surface, @offer, "refresh", 0}}}
      ),
      outbound("extension_panel_declared", "apply", @row, @aux, @payload),
      outbound("extension_panel_declared_empty", "clear", 0, 0, "")
    ]
  end

  @spec control(String.t(), String.t()) :: map()
  defp control(id, key),
    do: %{action_id: id, label: "Run", key: key, accessibility_label: "Run", tone: 1}

  @spec inbound(String.t(), map()) :: Messages.fixture()
  defp inbound(name, card) do
    payload =
      card |> encoder_fields() |> Encode.encode_gui_popover_card() |> IO.iodata_to_binary()

    bytes = <<0xBC, byte_size(payload)::32, payload::binary>>
    tree = Schema.command_fields("gui_popover_card", card)
    Messages.inbound("gui_popover_card", name, bytes, tree, "protocol_docs")
  end

  @spec encoder_fields(map()) :: map()
  defp encoder_fields(card) do
    %{
      card
      | surface_id: :extension_panel,
        placement: :dock_right,
        size_hint: :medium,
        extent_kind: :auto,
        chrome_anchor: :none,
        actions: Enum.map(card.actions, &%{&1 | tone: :accent})
    }
  end

  @spec outbound(String.t(), String.t(), non_neg_integer(), non_neg_integer(), binary()) ::
          Messages.fixture()
  defp outbound(name, id, row, aux, payload) do
    Messages.gui_action(
      "surface_action_payload",
      name,
      record(
        surface_id: u8(@surface),
        offer: u64(@offer),
        action_id: str8(id),
        row_id: u64(row),
        aux_id: u64(aux),
        payload: str16(payload)
      ),
      &Protocol.decode_event/1,
      {:ok, {:gui_action, {:surface_action_payload, @surface, @offer, id, row, aux, payload}}}
    )
  end

  # Check the large case without putting hundreds of kilobytes of repeated text into the golden JSON files.
  @spec check_payload_limits!(map()) :: :ok
  defp check_payload_limits!(card) do
    maximum = String.duplicate("λ", 32_767) <> "!"
    [first, last] = card.payload_actions

    _ =
      inbound("extension_panel_payload_max", %{
        card
        | payload_actions: [first, %{last | payload: maximum}]
      })

    _ = outbound("extension_panel_payload_max", "clear", 0, 0, maximum)

    overflow = %{card | payload_actions: [first, %{last | payload: maximum <> "!"}]}
    _ = overflow |> encoder_fields() |> Encode.encode_gui_popover_card()
    raise "the generated PopoverCard encoder accepted a 65,536-byte payload"
  rescue
    error in EncodingError ->
      %EncodingError{field_path: [:payload_actions, 1, :payload], actual: 65_536, max: 65_535} =
        error

      :ok
  end
end
