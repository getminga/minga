defmodule Minga.Test.ProtocolGolden.Messages do
  @moduledoc """
  Golden fixtures for whole protocol messages, in both directions (#5429).

  `Minga.Test.ProtocolGolden` covers the payload units the schema generates decoders for. This module covers every message a frontend decodes or encodes by hand:

    * `beam_to_frontend/0`: every `beam_to_frontend` opcode the BEAM sends, whether a frontend decodes it by hand or with a decoder generated from `docs/protocol_schema.toml` (#5508), each in its populated form. The payload is the whole command, opcode and framing included, exactly as the production encoder in `lib/` wrote it, and the expected value is what a decoder must read from it. `gui_cursorline` has none because the BEAM never sends it.
    * `frontend_to_beam/0`: each `frontend_to_beam` opcode and each `gui_action` kind. The payload is built from the protocol docs, and the production decoder in `lib/` must read the term the fixture states from it, so the bytes are bytes the BEAM accepts. The expected value is what an encoder is given to produce those bytes.

  Each fixture describes its bytes with `Minga.Test.ProtocolGolden.Wire`, and building it checks that description against the real bytes, so an expected value that disagrees with the BEAM fails here rather than in a decoder's test. See `Minga.Test.ProtocolGolden.Wire` for the expected-value format.

  Fixture names are `<message>.<case>` for opcodes and `gui_action.<kind>.<case>` for actions, so a decoder ticket finds its fixtures by prefix.
  """

  alias Minga.Test.ProtocolGolden.Schema
  alias Minga.Test.ProtocolGolden.Wire

  @typedoc "One message golden fixture."
  @type fixture :: %{
          name: String.t(),
          direction: String.t(),
          message: String.t(),
          action: String.t() | nil,
          opcode: non_neg_integer(),
          source: String.t(),
          payload: binary(),
          expected: Wire.value()
        }

  @inbound_modules [
    Minga.Test.ProtocolGolden.Messages.Lifecycle,
    Minga.Test.ProtocolGolden.Messages.Chrome,
    Minga.Test.ProtocolGolden.Messages.Window,
    Minga.Test.ProtocolGolden.Messages.Agent,
    Minga.Test.ProtocolGolden.Messages.Popups,
    Minga.Test.ProtocolGolden.Messages.Panels,
    Minga.Test.ProtocolGolden.Messages.Surfaces
  ]

  @outbound_modules [
    Minga.Test.ProtocolGolden.Messages.Input,
    Minga.Test.ProtocolGolden.Messages.GuiActions
  ]

  @doc "Fixtures for every `beam_to_frontend` opcode the BEAM sends, in opcode order."
  @spec beam_to_frontend() :: [fixture()]
  def beam_to_frontend, do: @inbound_modules |> Enum.flat_map(& &1.fixtures()) |> sort()

  @doc "Fixtures for every `frontend_to_beam` opcode and `gui_action` kind, in opcode and action order."
  @spec frontend_to_beam() :: [fixture()]
  def frontend_to_beam, do: @outbound_modules |> Enum.flat_map(& &1.fixtures()) |> sort()

  @spec sort([fixture()]) :: [fixture()]
  defp sort(fixtures) do
    actions = Map.new(Schema.gui_actions())

    fixtures
    |> Enum.with_index()
    |> Enum.sort_by(fn {f, index} -> {f.opcode, Map.get(actions, f.action, 0), index} end)
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  An inbound fixture: `encoded` is the command the production encoder wrote, and `body` describes the bytes after the opcode and any length prefix the opcode's framing has. For a sectioned opcode `body` is a `Wire.sections/2` node.
  """
  @spec inbound(String.t(), String.t(), binary(), Wire.wire_node(), String.t()) :: fixture()
  def inbound(message, case_name, encoded, body, source \\ "beam_encoder") do
    %{"value" => opcode, "framing" => framing, "direction" => "beam_to_frontend"} =
      Schema.opcode(message)

    described = Wire.bytes(command(opcode, framing, body))
    check_bytes!("#{message}.#{case_name}", described, encoded)

    %{
      name: "#{message}.#{case_name}",
      direction: "beam_to_frontend",
      message: message,
      action: nil,
      opcode: opcode,
      source: source,
      payload: encoded,
      expected: Wire.value(body)
    }
  end

  @doc """
  An outbound fixture: `body` describes the bytes after the opcode and any length prefix, and `decode` is the production decoder, which must return `beam` for those bytes.
  """
  @spec outbound(String.t(), String.t(), Wire.wire_node(), (binary() -> term()), term()) ::
          fixture()
  def outbound(message, case_name, body, decode, beam) do
    %{"value" => opcode, "direction" => "frontend_to_beam"} = entry = Schema.opcode(message)
    payload = Wire.bytes(command(opcode, Map.get(entry, "framing", "custom"), body))
    check_decoded!("#{message}.#{case_name}", decode.(payload), beam)

    %{
      name: "#{message}.#{case_name}",
      direction: "frontend_to_beam",
      message: message,
      action: nil,
      opcode: opcode,
      source: "protocol_docs",
      payload: payload,
      expected: Wire.value(body)
    }
  end

  @doc "A `gui_action` fixture: `body` describes the action's payload after its kind byte."
  @spec gui_action(String.t(), String.t(), Wire.wire_node(), (binary() -> term()), term()) ::
          fixture()
  def gui_action(action, case_name, body, decode, beam) do
    kind = Schema.gui_action(action)
    payload = <<Schema.opcode("gui_action")["value"], kind>> <> Wire.bytes(body)
    check_decoded!("gui_action.#{action}.#{case_name}", decode.(payload), beam)

    %{
      name: "gui_action.#{action}.#{case_name}",
      direction: "frontend_to_beam",
      message: "gui_action",
      action: action,
      opcode: Schema.opcode("gui_action")["value"],
      source: "protocol_docs",
      payload: payload,
      expected: Wire.value(body)
    }
  end

  @spec command(non_neg_integer(), String.t(), Wire.wire_node()) :: Wire.wire_node()
  defp command(opcode, "len16", body),
    do: Wire.record([{nil, Wire.u8(opcode)}, {nil, Wire.sized(16, body)}])

  defp command(opcode, "len32", body),
    do: Wire.record([{nil, Wire.u8(opcode)}, {nil, Wire.sized(32, body)}])

  defp command(opcode, "fixed:" <> size, body) do
    node = Wire.record([{nil, Wire.u8(opcode)}, {nil, body}])
    size = String.to_integer(size)

    case byte_size(Wire.bytes(node)) do
      ^size -> node
      other -> raise ArgumentError, "opcode #{opcode} is fixed:#{size}, described #{other} bytes"
    end
  end

  defp command(opcode, framing, body) when framing in ["sectioned", "sectioned32", "custom"],
    do: Wire.record([{nil, Wire.u8(opcode)}, {nil, body}])

  @spec check_bytes!(String.t(), binary(), binary()) :: :ok
  defp check_bytes!(_name, same, same), do: :ok

  defp check_bytes!(name, described, encoded) do
    offset = first_difference(described, encoded, 0)

    raise ArgumentError, """
    golden fixture #{name}: the description does not match the encoder's bytes at offset #{offset}
      described (#{byte_size(described)} bytes): #{inspect(described, limit: :infinity)}
      encoded   (#{byte_size(encoded)} bytes): #{inspect(encoded, limit: :infinity)}
    """
  end

  @spec check_decoded!(String.t(), term(), term()) :: :ok
  defp check_decoded!(_name, same, same), do: :ok

  defp check_decoded!(name, decoded, beam) do
    raise ArgumentError, """
    golden fixture #{name}: the BEAM decoder read a different term
      decoded:  #{inspect(decoded, limit: :infinity)}
      expected: #{inspect(beam, limit: :infinity)}
    """
  end

  @spec first_difference(binary(), binary(), non_neg_integer()) :: non_neg_integer()
  defp first_difference(<<a, rest_a::binary>>, <<a, rest_b::binary>>, n),
    do: first_difference(rest_a, rest_b, n + 1)

  defp first_difference(_a, _b, n), do: n

  @doc "Writes fixtures as a JSON array with one fixture per line."
  @spec json([fixture()]) :: String.t()
  def json(fixtures) do
    lines =
      Enum.map(fixtures, fn f ->
        fields =
          [
            {"name", {:text, f.name}},
            {"direction", {:text, f.direction}},
            {"message", {:text, f.message}}
          ] ++
            if(f.action, do: [{"action", {:text, f.action}}], else: []) ++
            [
              {"opcode", {:int, f.opcode}},
              {"source", {:text, f.source}},
              {"payload", {:text, Base.encode64(f.payload)}},
              {"expected", f.expected}
            ]

        Wire.json({:object, fields})
      end)

    IO.iodata_to_binary(["[\n", Enum.intersperse(lines, ",\n"), "\n]\n"])
  end
end
