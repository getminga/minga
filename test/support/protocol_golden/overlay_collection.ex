defmodule Minga.Test.ProtocolGolden.OverlayCollection do
  @moduledoc "Numeric wire fixtures for the overlay collection reserved by #6459."

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema
  alias Minga.Test.ProtocolGolden.Wire

  @message "gui_overlay_collection"
  @opcode 0xC6
  @examples Path.expand("../../../specs/overlay-collection-capacity/wire-examples.txt", __DIR__)
  @external_resource @examples

  @doc "Positive whole commands, frozen independently of the runtime codec."
  @spec commands() :: [Messages.fixture()]
  def commands do
    active?()

    examples =
      Map.new(packets(), fn %{"name" => name, "payload" => payload} -> {name, payload} end)

    first = source("e", "m", 3, 0x51AFEF, 0x66, "é")
    second = source("f", "n", 0, 0, 0xFF, "")

    for {name, sources, panes} <- [
          {"split", [first], [pane(1, 101, [{0, 2, 5}]), pane(2, 102, [{0, 4, 3}])]},
          {"rebound-with-replacement", [first],
           [pane(1, 101, [{0, 2, 5}]), pane(2, 103, [{0, 4, 3}])]},
          {"two-sources", [first, second],
           [pane(1, 101, [{0, 2, 5}, {1, 3, 1}]), pane(2, 102, [{0, 4, 3}, {1, 0, 1}])]},
          {"withdraw-one-source", [second],
           [pane(1, 101, [{0, 3, 1}]), pane(2, 102, [{0, 0, 1}])]},
          {"clear", [], []}
        ] do
      body = record(sources: list(16, sources), panes: list(16, panes))
      payload = bytes(record([{nil, u8(@opcode)}, {nil, sized(32, body)}]))
      command_length = byte_size(payload)

      <<_packet_length::32, 0x10, _begin_fields::96, command::binary-size(^command_length),
        _rest::binary>> = examples |> Map.fetch!(name) |> Base.decode64!()

      if command != payload, do: raise("#{name}: overlay command differs from its packet example")

      %{
        name: "#{@message}.#{name}",
        direction: "beam_to_frontend",
        message: @message,
        action: nil,
        opcode: @opcode,
        source: "protocol_docs",
        payload: payload,
        expected: value(body)
      }
    end
  end

  @doc "The same commands enter live coverage when the reserved opcode is activated."
  @spec active_commands() :: [Messages.fixture()]
  def active_commands do
    if active?(), do: commands(), else: []
  end

  @spec active?() :: boolean()
  defp active? do
    entries =
      Enum.filter(Schema.opcodes(), fn entry ->
        entry["name"] == @message or
          (entry["direction"] == "beam_to_frontend" and entry["value"] == @opcode)
      end)

    case entries do
      [] ->
        false

      [
        %{
          "name" => @message,
          "value" => @opcode,
          "direction" => "beam_to_frontend",
          "framing" => "len32"
        }
      ] ->
        true

      _ ->
        raise "#{@message} is reserved as BEAM-to-frontend len32 opcode 0xC6"
    end
  end

  @doc "Packet and ingress prefix examples from the checked overlay specification."
  @spec packets() :: [map()]
  def packets do
    @examples
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "#"))
    |> Enum.map(fn line ->
      [name, expected, hex] = String.split(line, " | ", parts: 3)

      bytes =
        hex
        |> String.replace("OVERLAY_COLLECTION", Base.encode16(<<@opcode>>))
        |> String.replace(" ", "")
        |> Base.decode16!()

      %{"name" => name, "expected" => expected, "payload" => Base.encode64(bytes)}
    end)
  end

  @spec source(
          String.t(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          String.t()
        ) ::
          Wire.wire_node()
  defp source(extension, id, shape, color, opacity, content) do
    record(
      extension: str8(extension),
      overlay_id: str8(id),
      shape: u8(shape),
      fg: rgb(color),
      opacity: u8(opacity),
      content: str16(content)
    )
  end

  @spec pane(non_neg_integer(), non_neg_integer(), [
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ]) :: Wire.wire_node()
  defp pane(id, presentation, positions) do
    placements =
      for {slot, row, col} <- positions do
        record(source_slot: u8(slot), row: u16(row), col: u16(col))
      end

    record(
      window_id: u16(id),
      text_presentation_id: u64(presentation),
      placements: list(16, placements)
    )
  end
end
