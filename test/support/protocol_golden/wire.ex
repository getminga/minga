defmodule Minga.Test.ProtocolGolden.Wire do
  @moduledoc """
  A typed description of one message's bytes, used to write the expected values of the message golden fixtures.

  Each fixture describes its message as a tree of typed nodes, in wire order. The tree serves two purposes:

    * `bytes/1` serializes it, so the task can check that the description matches the bytes the production encoder wrote, byte for byte, before it records anything. A description that disagrees with the BEAM fails `mix protocol.golden`, so a wrong expectation never reaches the manifest.
    * `value/1` projects it to the expected value a Rust or Go test compares a decoder's output with. Framing (opcodes, lengths, counts, section ids) is in the bytes and is left out of the value.

  The expected-value format, which the Rust and Go tests rely on:

    * A record is a JSON object. Field names are the protocol's snake_case names in Go PascalCase (`frame_seq` is `FrameSeq`, `id` is `ID`), the same rule the generated golden units use.
    * Every integer is a JSON number: unsigned and signed integers, enum values and flag bytes alike, as the wire carries them. A boolean byte is 0 or 1.
    * A length-prefixed string is a JSON string when its bytes are valid UTF-8, and `{"base64": "..."}` when they are not. A fixed-size byte array (an identity) is always `{"base64": "..."}`.
    * A list is a JSON array, in wire order.
    * A sectioned body is an object keyed by section name, holding only the sections the bytes carry.
    * A field the bytes do not carry, because a tag or flag says it is absent, is left out of its object.
    * Inside a section or structure the schema describes, a field the schema marks optional or conditional keeps its place with its zero value when the bytes leave it out, as the generated decoders read it.
    * A float is a JSON number with a fraction or exponent; a signed integer may be negative.

  For a frontend-to-BEAM fixture, `expected` records the wire fields an encoder is given, in this same format. The term the BEAM's real decoder reads from the bytes is checked when the fixtures are written, but it is not written into the fixture, because it is an Elixir term no other language can compare.
  """

  import Bitwise

  @typedoc "A field name, or `nil` for bytes that are framing and stay out of the expected value."
  @type name :: String.t() | nil

  @typedoc "One typed piece of a message."
  @type wire_node ::
          {:uint, pos_integer(), non_neg_integer()}
          | {:sint, pos_integer(), integer()}
          | {:float, 32 | 64, float()}
          | {:str, 0 | 8 | 16 | 32, binary()}
          | {:fixed, binary()}
          | {:record, [{name(), wire_node()}]}
          | {:list, 8 | 16 | 32 | nil, [wire_node()]}
          | {:sized, 16 | 32, wire_node()}
          | {:sections, 16 | 32, [{non_neg_integer(), String.t(), wire_node()}]}
          | {:raw, binary()}
          | {:absent, wire_node()}
          | {:section, non_neg_integer(), 16 | 32, wire_node()}
          | {:concat, [wire_node()]}

  @typedoc "An expected value, before it is written as JSON."
  @type value ::
          {:int, integer()}
          | {:float, float()}
          | {:text, binary()}
          | {:blob, binary()}
          | {:array, [value()]}
          | {:object, [{String.t(), value()}]}

  @spec u8(non_neg_integer()) :: wire_node()
  def u8(v), do: uint(8, v)
  @spec u16(non_neg_integer()) :: wire_node()
  def u16(v), do: uint(16, v)
  @spec u24(non_neg_integer()) :: wire_node()
  def u24(v), do: uint(24, v)
  @spec u32(non_neg_integer()) :: wire_node()
  def u32(v), do: uint(32, v)
  @spec u64(non_neg_integer()) :: wire_node()
  def u64(v), do: uint(64, v)
  @spec i8(integer()) :: wire_node()
  def i8(v), do: {:sint, 8, v}
  @spec i16(integer()) :: wire_node()
  def i16(v), do: {:sint, 16, v}
  @spec i32(integer()) :: wire_node()
  def i32(v), do: {:sint, 32, v}
  @spec f32(float()) :: wire_node()
  def f32(v), do: {:float, 32, v}
  @spec f64(float()) :: wire_node()
  def f64(v), do: {:float, 64, v}

  @doc "A 24-bit 0xRRGGBB colour."
  @spec rgb(non_neg_integer()) :: wire_node()
  def rgb(v), do: uint(24, v)

  @spec str8(binary()) :: wire_node()
  def str8(text), do: {:str, 8, text}
  @spec str16(binary()) :: wire_node()
  def str16(text), do: {:str, 16, text}
  @spec str32(binary()) :: wire_node()
  def str32(text), do: {:str, 32, text}

  @doc "A string with no length of its own, which runs to the end of its command or length-prefixed body."
  @spec rest_str(binary()) :: wire_node()
  def rest_str(text), do: {:str, 0, text}

  @doc "A fixed-size byte array, such as a 16-byte identity."
  @spec fixed(binary()) :: wire_node()
  def fixed(bytes) when is_binary(bytes), do: {:fixed, bytes}

  @doc "Bytes that are framing or padding: serialized, never projected. Use it only for bytes a decoder skips."
  @spec raw(binary()) :: wire_node()
  def raw(bytes) when is_binary(bytes), do: {:raw, bytes}

  @doc "A field the bytes do not carry: it serializes to nothing and projects to the value of `node`, normally a zero value."
  @spec absent(wire_node()) :: wire_node()
  def absent(node), do: {:absent, node}

  @doc "A record. Entries are `{snake_name, node}`; a `nil` name marks framing that stays out of the value."
  @spec record([{atom() | String.t() | nil, wire_node()}]) :: wire_node()
  def record(entries) do
    {:record, Enum.map(entries, fn {name, node} -> {field_name(name), node} end)}
  end

  @doc "A list with its element count in front, as `count_bits` wide, or no count when `nil`."
  @spec list(8 | 16 | 32 | nil, [wire_node()]) :: wire_node()
  def list(count_bits, items), do: {:list, count_bits, items}

  @doc "A node preceded by its own byte length."
  @spec sized(16 | 32, wire_node()) :: wire_node()
  def sized(len_bits, node), do: {:sized, len_bits, node}

  @doc "A u8 section count, then `id:u8 + len + body` per section, projected as an object keyed by section name."
  @spec sections(16 | 32, [{non_neg_integer(), atom() | String.t(), wire_node()}]) :: wire_node()
  def sections(len_bits, sections) do
    {:sections, len_bits,
     Enum.map(sections, fn {id, name, node} -> {id, field_name(name), node} end)}
  end

  @doc "One section with no count in front: `id:u8 + len + body`, projected as the body."
  @spec section(non_neg_integer(), 16 | 32, wire_node()) :: wire_node()
  def section(id, len_bits, node), do: {:section, id, len_bits, node}

  @doc "Lists split across several nodes (such as a section that repeats), projected as one list in order."
  @spec concat([wire_node()]) :: wire_node()
  def concat(nodes), do: {:concat, nodes}

  @doc "Converts a snake_case protocol name to the Go PascalCase key the expected values use."
  @spec field_name(atom() | String.t() | nil) :: String.t() | nil
  def field_name(nil), do: nil
  def field_name(name) when is_atom(name), do: field_name(Atom.to_string(name))

  def field_name(name) when is_binary(name) do
    name
    |> String.split("_")
    |> Enum.map_join(fn
      "id" -> "ID"
      "fg" -> "FG"
      "bg" -> "BG"
      "url" -> "URL"
      "ip" -> "IP"
      "lsp" -> "LSP"
      part -> String.capitalize(part)
    end)
  end

  # ── Serialization ─────────────────────────────────────────────────────────

  @doc "The bytes a node describes."
  @spec bytes(wire_node()) :: binary()
  def bytes(node), do: node |> serialize() |> IO.iodata_to_binary()

  @spec serialize(wire_node()) :: iodata()
  defp serialize({:uint, bits, v}) when v >= 0 and v < 1 <<< bits, do: <<v::size(bits)>>
  defp serialize({:uint, bits, v}), do: raise(ArgumentError, "#{v} does not fit in u#{bits}")

  defp serialize({:sint, bits, v}) when v >= -(1 <<< (bits - 1)) and v < 1 <<< (bits - 1),
    do: <<v::signed-size(bits)>>

  defp serialize({:sint, bits, v}), do: raise(ArgumentError, "#{v} does not fit in i#{bits}")
  defp serialize({:float, bits, v}), do: <<v::float-size(bits)>>
  defp serialize({:str, bits, text}), do: [<<byte_size(text)::size(bits)>>, text]
  defp serialize({:fixed, bytes}), do: bytes
  defp serialize({:raw, bytes}), do: bytes
  defp serialize({:absent, _node}), do: []

  defp serialize({:record, entries}),
    do: Enum.map(entries, fn {_name, node} -> serialize(node) end)

  defp serialize({:list, nil, items}), do: Enum.map(items, &serialize/1)

  defp serialize({:list, bits, items}),
    do: [<<length(items)::size(bits)>> | Enum.map(items, &serialize/1)]

  defp serialize({:sized, bits, node}) do
    body = bytes(node)
    [<<byte_size(body)::size(bits)>>, body]
  end

  defp serialize({:section, id, bits, node}) do
    body = bytes(node)
    [<<id::8, byte_size(body)::size(bits)>>, body]
  end

  defp serialize({:concat, nodes}), do: Enum.map(nodes, &serialize/1)

  defp serialize({:sections, bits, sections}) do
    [
      <<length(sections)::8>>
      | Enum.map(sections, fn {id, _name, node} ->
          body = bytes(node)
          [<<id::8, byte_size(body)::size(bits)>>, body]
        end)
    ]
  end

  defp uint(bits, v) when is_integer(v), do: {:uint, bits, v}

  # ── Projection ────────────────────────────────────────────────────────────

  @doc "The expected value a node projects to."
  @spec value(wire_node()) :: value()
  def value({:uint, _bits, v}), do: {:int, v}
  def value({:sint, _bits, v}), do: {:int, v}
  def value({:float, _bits, v}), do: {:float, v}
  def value({:str, _bits, text}), do: {:text, text}
  def value({:fixed, bytes}), do: {:blob, bytes}
  def value({:list, _bits, items}), do: {:array, Enum.map(items, &value/1)}
  def value({:sized, _bits, node}), do: value(node)
  def value({:absent, node}), do: value(node)
  def value({:section, _id, _bits, node}), do: value(node)

  def value({:concat, nodes}) do
    {:array, Enum.flat_map(nodes, fn node -> node |> value() |> elem(1) end)}
  end

  def value({:record, entries}) do
    {:object, for({name, node} <- entries, name != nil, do: {name, value(node)})}
  end

  def value({:sections, _bits, sections}) do
    {:object, for({_id, name, node} <- sections, do: {name, value(node)})}
  end

  # ── JSON ──────────────────────────────────────────────────────────────────

  @doc "Writes an expected value as JSON, keeping object fields in wire order."
  @spec json(value()) :: iodata()
  def json({:int, v}), do: Integer.to_string(v)
  def json({:float, v}), do: JSON.encode!(v)

  def json({:text, text}) do
    case String.valid?(text) do
      true -> JSON.encode!(text)
      false -> json({:blob, text})
    end
  end

  def json({:blob, bytes}), do: ["{\"base64\":", JSON.encode!(Base.encode64(bytes)), "}"]
  def json({:array, items}), do: ["[", Enum.map_intersperse(items, ",", &json/1), "]"]

  def json({:object, fields}) do
    [
      "{",
      Enum.map_intersperse(fields, ",", fn {k, v} -> [JSON.encode!(k), ":", json(v)] end),
      "}"
    ]
  end
end
