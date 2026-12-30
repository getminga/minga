defmodule Minga.Test.ProtocolGolden.Schema do
  @moduledoc """
  Builds `Minga.Test.ProtocolGolden.Wire` nodes for the parts of a message that `docs/protocol_schema.toml` describes: sections, structures and command-field prefixes.

  A hand-decoded message often carries described parts inside it, and its decoder reads them with the generated section decoders. Typing those parts from the schema keeps their expected values keyed exactly as the generated golden units are, and keeps a hand-typed description from drifting from the schema. Values are maps keyed by the schema's field names as atoms.

  A field the bytes do not carry, because a conditional tail's guard is false or an optional trailing field is left out, projects to its zero value, which is what the generated decoders return for it.
  """

  alias Minga.Test.ProtocolGolden.Wire

  @schema_path "docs/protocol_schema.toml"
  @external_resource @schema_path
  @schema @schema_path |> File.read!() |> Toml.decode!()

  @structures Map.new(@schema["structures"], &{&1["name"], &1})
  @sections Map.new(@schema["sections"], &{{&1["opcode"], &1["name"]}, &1})
  @command_fields Map.new(@schema["command_fields"], &{&1["opcode"], &1})
  @opcodes Map.new(@schema["opcodes"], &{&1["name"], &1})
  @gui_actions Map.new(@schema["gui_actions"], &{&1["name"], &1["value"]})

  @primitive_bits %{"u8" => 8, "u16" => 16, "u24" => 24, "rgb" => 24, "u32" => 32, "u64" => 64}
  @string_bits %{"string8" => 8, "string16" => 16, "string32" => 32}
  @count_bits %{"u8" => 8, "u16" => 16, "u32" => 32}

  @doc "The schema entry for an opcode, by name."
  @spec opcode(String.t()) :: map()
  def opcode(name), do: Map.fetch!(@opcodes, name)

  @doc "Every opcode entry in the schema."
  @spec opcodes() :: [map()]
  def opcodes, do: @schema["opcodes"]

  @doc "Every `gui_action` kind, as `{name, value}`."
  @spec gui_actions() :: [{String.t(), non_neg_integer()}]
  def gui_actions, do: Enum.map(@schema["gui_actions"], &{&1["name"], &1["value"]})

  @doc "The value of a `gui_action` kind."
  @spec gui_action(String.t()) :: non_neg_integer()
  def gui_action(name), do: Map.fetch!(@gui_actions, name)

  @doc "A described section's body, for `{opcode, section}`."
  @spec section(String.t(), String.t(), map() | [map()]) :: Wire.wire_node()
  def section(opcode, name, value) do
    case Map.fetch!(@sections, {opcode, name}) do
      %{"layout" => "counted_array", "count_type" => count, "element" => element} ->
        Wire.list(Map.fetch!(@count_bits, count), Enum.map(value, &element(element, &1)))

      %{"fields" => _} = section ->
        record(section, value)
    end
  end

  @doc "A section's id, for `{opcode, section}`."
  @spec section_id(String.t(), String.t()) :: non_neg_integer()
  def section_id(opcode, name), do: Map.fetch!(@sections, {opcode, name})["id"]

  @doc "A described section as a `Wire.sections/2` entry."
  @spec section_entry(String.t(), String.t(), map() | [map()]) ::
          {non_neg_integer(), String.t(), Wire.wire_node()}
  def section_entry(opcode, name, value),
    do: {section_id(opcode, name), name, section(opcode, name, value)}

  @doc "A named structure."
  @spec structure(String.t(), map()) :: Wire.wire_node()
  def structure(name, value), do: record(Map.fetch!(@structures, name), value)

  @doc "An opcode's command fields: its whole body, or the start of it when the schema marks it `prefix`."
  @spec command_fields(String.t(), map()) :: Wire.wire_node()
  def command_fields(opcode, value), do: record(Map.fetch!(@command_fields, opcode), value)

  @doc "The record fields of an entry, as `{name, node}` pairs, for splicing into a larger hand-typed record."
  @spec fields(String.t() | {String.t(), String.t()}, map()) :: [{String.t(), Wire.wire_node()}]
  def fields({opcode, name}, value),
    do: entry_fields(Map.fetch!(@sections, {opcode, name}), value)

  def fields(structure, value), do: entry_fields(Map.fetch!(@structures, structure), value)

  @spec record(map(), map()) :: Wire.wire_node()
  defp record(entry, value), do: {:record, entry_fields(entry, value)}

  @spec entry_fields(map(), map()) :: [{String.t(), Wire.wire_node()}]
  defp entry_fields(entry, value) do
    head = Enum.map(Map.get(entry, "fields", []), &field(&1, value))

    tail =
      case Map.get(entry, "conditional_tail") do
        nil ->
          []

        %{"guard" => guard, "fields" => fields} ->
          carried = guard_holds?(guard, value)
          Enum.map(fields, &tail_field(&1, value, carried))
      end

    head ++ tail
  end

  @spec tail_field(map(), map(), boolean()) :: {String.t(), Wire.wire_node()}
  defp tail_field(field, value, true), do: field(field, value)

  defp tail_field(field, _value, false),
    do: {Wire.field_name(field["name"]), Wire.absent(zero(field))}

  @spec field(map(), map()) :: {String.t(), Wire.wire_node()}
  defp field(%{"name" => name, "optional" => true} = field, value) do
    case Map.fetch(value, String.to_atom(name)) do
      {:ok, v} -> {Wire.field_name(name), node(field, v)}
      :error -> {Wire.field_name(name), Wire.absent(zero(field))}
    end
  end

  defp field(%{"name" => name} = field, value) do
    case Map.fetch(value, String.to_atom(name)) do
      {:ok, v} -> {Wire.field_name(name), node(field, v)}
      :error -> raise ArgumentError, "missing schema field #{name} in #{inspect(value)}"
    end
  end

  @spec node(map(), term()) :: Wire.wire_node()
  defp node(%{"type" => type}, v) when is_map_key(@primitive_bits, type),
    do: {:uint, Map.fetch!(@primitive_bits, type), v}

  defp node(%{"type" => type}, v) when is_map_key(@string_bits, type),
    do: {:str, Map.fetch!(@string_bits, type), v}

  defp node(%{"type" => "enum"}, v), do: {:uint, 8, v}
  defp node(%{"type" => "struct", "element" => element}, v), do: structure(element, v)

  defp node(%{"type" => "counted_array", "count_type" => count, "element" => element}, values),
    do: Wire.list(Map.fetch!(@count_bits, count), Enum.map(values, &element(element, &1)))

  @spec element(String.t(), term()) :: Wire.wire_node()
  defp element(element, v) when is_map_key(@structures, element), do: structure(element, v)
  defp element(type, v), do: node(%{"type" => type}, v)

  @spec zero(map()) :: Wire.wire_node()
  defp zero(%{"type" => type} = field) when is_map_key(@primitive_bits, type), do: node(field, 0)
  defp zero(%{"type" => type} = field) when is_map_key(@string_bits, type), do: node(field, "")
  defp zero(%{"type" => "enum"} = field), do: node(field, 0)
  defp zero(%{"type" => "counted_array"} = field), do: node(field, [])

  defp zero(%{"type" => "struct", "element" => element}) do
    {:record,
     Enum.map(Map.fetch!(@structures, element)["fields"], fn f ->
       {Wire.field_name(f["name"]), zero(f)}
     end)}
  end

  @spec guard_holds?(String.t(), map()) :: boolean()
  defp guard_holds?(guard, value) do
    [name, op, literal] = String.split(guard, " ", parts: 3)
    actual = Map.fetch!(value, String.to_atom(name))
    expected = String.to_integer(literal)

    case op do
      "==" -> actual == expected
      "!=" -> actual != expected
      ">=" -> actual >= expected
    end
  end
end
