defmodule Minga.Mix.ProtocolGenerator.Rust do
  @moduledoc """
  Writes the Rust half of the protocol: the generated modules of the `minga-wire` crate under `rust/minga-wire/src/generated/`.

  `Minga.Mix.ProtocolGenerator` calls `render/2` once per file with the validated schema, enum reprs attached. The output follows the provable subset recorded on #5399, so every generated decoder and encoder is built from the byte primitives in `rust/minga-wire/src/codec.rs`: plain `while` loops with an index, `match` on every error path in place of `?`, and messages as plain structs of integers, enums, `Vec` and nested structs.

  An opcode is generated when the schema describes all of it: a `command_fields` entry not marked `prefix = true`, or a sectioned framing whose sections are all described. Every other `beam_to_frontend` opcode has a hand-written module under `rust/minga-wire/src/hand/`, which the generated `Command` decoder calls, so the ticket that decodes it edits only that module.
  """

  @root "rust/minga-wire/src/generated"
  @files ~w(mod.rs opcodes.rs enums.rs messages.rs decode.rs encode.rs command.rs golden.rs)

  # Opcodes the schema describes whole but whose rows are decoded by hand.
  # Rows are read through one borrowed buffer (#5398), so they stay with the row-decoding ticket.
  @hand_row_opcodes ~w(gui_window_viewport_delta)

  @primitive_sizes %{"u8" => 1, "u16" => 2, "u24" => 3, "u32" => 4, "u64" => 8, "rgb" => 3}
  @string_header_sizes %{"string8" => 1, "string16" => 2, "string32" => 4}
  @element_wire_types ~w(u8 u16 u24 u32 u64 rgb string8 string16 string32)

  @rust_keywords ~w(as async await break const continue crate dyn else enum extern false fn for gen if impl in let loop match mod move mut pub ref return self static struct super trait true try type union unsafe use where while abstract become box do final macro override priv typeof unsized virtual yield)

  # The Go field names the golden manifest is keyed by (see `Minga.Protocol.GoldenFields`).
  @go_acronyms %{
    "id" => "ID",
    "fg" => "FG",
    "bg" => "BG",
    "url" => "URL",
    "ip" => "IP",
    "lsp" => "LSP"
  }

  @type schema :: %{String.t() => term()}

  @doc "Every path this module writes, relative to the repository root."
  @spec paths() :: [Path.t()]
  def paths, do: Enum.map(@files, &Path.join(@root, &1))

  @doc "Renders the generated file at `path` from `schema`."
  @spec render(Path.t(), schema()) :: String.t()
  def render(path, schema) do
    model = model(schema)

    body =
      case Path.basename(path) do
        "mod.rs" -> mod_file()
        "opcodes.rs" -> opcodes_file(model)
        "enums.rs" -> enums_file(model)
        "messages.rs" -> messages_file(model)
        "decode.rs" -> decode_file(model)
        "encode.rs" -> encode_file(model)
        "command.rs" -> command_file(model)
        "golden.rs" -> golden_file(model)
      end

    IO.iodata_to_binary([header(), body])
  end

  @doc "The `beam_to_frontend` opcode names the generated code decodes, as opposed to the hand-written modules."
  @spec generated_opcode_names(schema()) :: [String.t()]
  def generated_opcode_names(schema),
    do: schema |> model() |> Map.fetch!(:generated) |> MapSet.to_list() |> Enum.sort()

  # ── Model ─────────────────────────────────────────────────────────────────

  @spec model(schema()) :: map()
  defp model(schema) do
    structures = Map.get(schema, "structures", [])
    smap = Map.new(structures, &{&1["name"], &1})
    sections = Map.get(schema, "sections", [])
    command_fields = Map.get(schema, "command_fields", [])
    cf_by_opcode = Map.new(command_fields, &{&1["opcode"], &1})
    sections_by_opcode = Enum.group_by(sections, & &1["opcode"])

    b2f =
      schema
      |> Map.fetch!("opcodes")
      |> Enum.filter(&(&1["direction"] == "beam_to_frontend"))
      |> Enum.sort_by(& &1["value"])

    generated =
      b2f
      |> Enum.filter(fn op ->
        name = op["name"]

        (Map.has_key?(cf_by_opcode, name) and not Map.get(cf_by_opcode[name], "prefix", false)) or
          (op["framing"] in ["sectioned", "sectioned32"] and
             Map.has_key?(sections_by_opcode, name) and
             not Enum.any?(sections_by_opcode[name], &custom?/1) and name not in @hand_row_opcodes)
      end)
      |> MapSet.new(& &1["name"])

    model = %{
      schema: schema,
      protocol_version: Map.fetch!(schema, "protocol_version"),
      opcodes: Map.fetch!(schema, "opcodes"),
      gui_actions: Map.get(schema, "gui_actions", []),
      enums: Map.get(schema, "enums", []),
      structures: structures,
      smap: smap,
      sections: sections,
      sections_by_opcode: sections_by_opcode,
      command_fields: command_fields,
      cf_by_opcode: cf_by_opcode,
      b2f: b2f,
      generated: generated
    }

    validate!(model)
    model
  end

  defp validate!(model) do
    type_names =
      Enum.map(model.enums, &pascal(&1["name"])) ++
        Enum.map(model.structures, &pascal(&1["name"])) ++
        Enum.map(inline_sections(model), &section_struct(&1)) ++
        Enum.map(model.command_fields, &cf_type/1) ++
        Enum.map(generated_sectioned(model), &pascal(&1["name"]))

    raise_dupes!(type_names, "Rust type names")

    fn_names =
      Enum.map(model.structures, &"decode_#{&1["name"]}") ++
        Enum.map(described_sections(model), &"decode_#{&1["opcode"]}_#{&1["name"]}") ++
        Enum.map(model.command_fields, &"decode_#{cf_fn(&1)}") ++
        Enum.map(generated_sectioned(model), &"decode_#{&1["name"]}")

    raise_dupes!(fn_names, "Rust decoder names")

    Enum.each(generated_ops(model), &check_fixed_size!(&1, model))
    Enum.each(generated_ops(model), &check_custom_optional!(&1, model))
  end

  # A custom-framed body runs to the end of the packet, so an optional trailing field would read the next command.
  defp check_custom_optional!(op, model) do
    cf = model.cf_by_opcode[op["name"]]

    if framing(op) == :custom and is_map(cf) and Enum.any?(all_fields(cf), &optional?/1) do
      Mix.raise(
        "Rust: #{op["name"]} is custom-framed, so its command_fields cannot have optional fields"
      )
    end
  end

  defp check_fixed_size!(op, model) do
    case {framing(op), model.cf_by_opcode[op["name"]]} do
      {{:fixed, size}, cf} when is_map(cf) ->
        body = fixed_record_size(cf, model.smap)

        unless body == size - 1 do
          Mix.raise(
            "Rust: #{op["name"]} is fixed:#{size} but its command_fields describe #{inspect(body)} body bytes"
          )
        end

      _ ->
        :ok
    end
  end

  defp raise_dupes!(names, label) do
    case names -- Enum.uniq(names) do
      [] -> :ok
      dupes -> Mix.raise("Rust: duplicate #{label}: #{Enum.join(Enum.uniq(dupes), ", ")}")
    end
  end

  defp custom?(section), do: Map.get(section, "layout") == "custom"
  defp counted_section?(section), do: Map.get(section, "layout") == "counted_array"

  defp repeatable?(section),
    do: counted_section?(section) and Map.get(section, "repeatable", false) == true

  defp described_sections(model), do: Enum.reject(model.sections, &custom?/1)
  defp inline_sections(model), do: Enum.reject(described_sections(model), &counted_section?/1)

  defp generated_ops(model),
    do: Enum.filter(model.b2f, &MapSet.member?(model.generated, &1["name"]))

  defp generated_sectioned(model),
    do: Enum.filter(generated_ops(model), &(not Map.has_key?(model.cf_by_opcode, &1["name"])))

  defp opcode_sections(model, name),
    do: model.sections_by_opcode |> Map.get(name, []) |> Enum.sort_by(& &1["id"])

  defp framing(%{"framing" => "fixed:" <> size}), do: {:fixed, String.to_integer(size)}
  defp framing(%{"framing" => framing}), do: String.to_atom(framing)

  defp framing_expr({:fixed, size}), do: "Framing::Fixed(#{size})"
  defp framing_expr(:len16), do: "Framing::Len16"
  defp framing_expr(:len32), do: "Framing::Len32"
  defp framing_expr(:sectioned), do: "Framing::Sectioned"
  defp framing_expr(:sectioned32), do: "Framing::Sectioned32"
  defp framing_expr(:custom), do: "Framing::Custom"

  defp header_len({:fixed, _}), do: 1
  defp header_len(:len16), do: 3
  defp header_len(:len32), do: 5
  defp header_len(_), do: 1

  defp all_fields(entry),
    do: Map.get(entry, "fields", []) ++ (get_in(entry, ["conditional_tail", "fields"]) || [])

  defp optional?(field), do: Map.get(field, "optional", false) == true

  defp element_field(element) when element in @element_wire_types, do: %{"type" => element}
  defp element_field(element), do: %{"type" => "struct", "element" => element}

  # The fewest bytes one value can take, used to refuse a count that cannot fit before decoding it.
  defp min_size(%{"type" => t}, _smap) when is_map_key(@primitive_sizes, t),
    do: @primitive_sizes[t]

  defp min_size(%{"type" => t}, _smap) when is_map_key(@string_header_sizes, t),
    do: @string_header_sizes[t]

  defp min_size(%{"type" => "enum", "repr" => repr}, _smap), do: @primitive_sizes[repr]
  defp min_size(%{"type" => "counted_array", "count_type" => ct}, _smap), do: @primitive_sizes[ct]

  defp min_size(%{"type" => "struct", "element" => element}, smap) do
    smap
    |> Map.fetch!(element)
    |> Map.get("fields", [])
    |> Enum.reject(&optional?/1)
    |> Enum.reduce(0, &(min_size(&1, smap) + &2))
  end

  defp fixed_record_size(entry, smap) do
    if Map.has_key?(entry, "conditional_tail") or
         Enum.any?(Map.get(entry, "fields", []), &optional?/1) do
      nil
    else
      Enum.reduce_while(Map.get(entry, "fields", []), 0, &add_fixed_size(&1, &2, smap))
    end
  end

  defp add_fixed_size(field, acc, smap) do
    case fixed_size(field, smap) do
      nil -> {:halt, nil}
      size -> {:cont, acc + size}
    end
  end

  defp fixed_size(%{"type" => t}, _smap) when is_map_key(@primitive_sizes, t),
    do: @primitive_sizes[t]

  defp fixed_size(%{"type" => "enum", "repr" => repr}, _smap), do: @primitive_sizes[repr]

  defp fixed_size(%{"type" => "struct", "element" => el}, smap),
    do: fixed_record_size(Map.fetch!(smap, el), smap)

  defp fixed_size(_field, _smap), do: nil

  # ── Names ─────────────────────────────────────────────────────────────────

  defp pascal(name), do: name |> String.split("_") |> Enum.map_join(&String.capitalize/1)

  defp field_ident(name) when name in @rust_keywords, do: name <> "_"
  defp field_ident(name), do: name

  defp local(name), do: "f_" <> name

  defp const_name(name), do: String.upcase(name)

  defp section_struct(section), do: pascal(section["opcode"]) <> pascal(section["name"])

  defp variant_name(name) do
    case pascal(name) do
      <<first, _::binary>> = n when first in ?0..?9 -> "V" <> n
      n -> n
    end
  end

  defp go_field_name(name) do
    name |> String.split("_") |> Enum.map_join(&Map.get(@go_acronyms, &1, String.capitalize(&1)))
  end

  defp hex(value), do: "0x" <> String.pad_leading(Integer.to_string(value, 16), 2, "0")

  # ── Types ─────────────────────────────────────────────────────────────────

  defp rust_type(%{"type" => t}) when t in ~w(u8 u16 u32 u64), do: t
  defp rust_type(%{"type" => t}) when t in ~w(u24 rgb), do: "u32"
  defp rust_type(%{"type" => t}) when is_map_key(@string_header_sizes, t), do: "Vec<u8>"
  defp rust_type(%{"type" => "enum", "enum" => name}), do: pascal(name)
  defp rust_type(%{"type" => "struct", "element" => el}), do: pascal(el)

  defp rust_type(%{"type" => "counted_array", "element" => el}),
    do: "Vec<#{rust_type(element_field(el))}>"

  defp zero(%{"type" => t}) when is_map_key(@primitive_sizes, t), do: "0"
  defp zero(%{"type" => t}) when is_map_key(@string_header_sizes, t), do: "Vec::new()"
  defp zero(%{"type" => "counted_array"}), do: "Vec::new()"
  defp zero(field), do: "#{rust_type(field)}::default()"

  # ── Files ─────────────────────────────────────────────────────────────────

  defp header do
    "// Code generated by mix protocol.gen from docs/protocol_schema.toml. DO NOT EDIT.\n\n"
  end

  defp mod_file do
    """
    //! The modules `mix protocol.gen` writes from `docs/protocol_schema.toml`. Regenerate them with `mix protocol.gen`; never edit them by hand.

    pub mod command;
    pub mod decode;
    pub mod encode;
    pub mod enums;
    #[cfg(test)]
    pub mod golden;
    pub mod messages;
    pub mod opcodes;
    """
  end

  defp opcodes_file(model) do
    b2f_values = Enum.map(model.b2f, & &1["value"])

    [
      "//! Opcode numbers, GUI action numbers and the framing each `beam_to_frontend` opcode declares.\n\n",
      "use crate::framing::Framing;\n\n",
      "/// The exact wire-contract version the frontend sends in `ready`. The BEAM admits only an exact match.\n",
      "pub const PROTOCOL_VERSION: u16 = #{model.protocol_version};\n\n",
      Enum.map(model.opcodes, fn op ->
        "/// `#{op["name"]}`, #{op["direction"]}.\npub const #{const_name(op["name"])}: u8 = #{hex(op["value"])};\n"
      end),
      "\n",
      Enum.map(model.gui_actions, fn action ->
        "/// The `#{action["name"]}` GUI action.\npub const GUI_ACTION_#{const_name(action["name"])}: u8 = #{hex(action["value"])};\n"
      end),
      "\n/// Every `beam_to_frontend` opcode, in numeric order. `minga-wire` consumes each one: `Command` has a variant for every entry.\n",
      "pub const BEAM_TO_FRONTEND: [u8; #{length(b2f_values)}] = [\n",
      Enum.map(model.b2f, &"    #{const_name(&1["name"])},\n"),
      "];\n\n",
      "/// The `beam_to_frontend` opcodes whose decoder is hand-written, in a module under `crate::hand`. The rest are decoded by generated code.\n",
      "pub const HAND_WRITTEN: [u8; #{length(model.b2f) - MapSet.size(model.generated)}] = [\n",
      model.b2f
      |> Enum.reject(&MapSet.member?(model.generated, &1["name"]))
      |> Enum.map(&"    #{const_name(&1["name"])},\n"),
      "];\n\n",
      "/// The schema name of a `beam_to_frontend` opcode.\n",
      "pub fn beam_to_frontend_name(opcode: u8) -> Option<&'static str> {\n    match opcode {\n",
      Enum.map(model.b2f, &"        #{const_name(&1["name"])} => Some(\"#{&1["name"]}\"),\n"),
      "        _ => None,\n    }\n}\n\n",
      "/// How the size of a `beam_to_frontend` opcode is read from the wire.\n",
      "pub fn framing_of(opcode: u8) -> Option<Framing> {\n    match opcode {\n",
      Enum.map(
        model.b2f,
        &"        #{const_name(&1["name"])} => Some(#{framing_expr(framing(&1))}),\n"
      ),
      "        _ => None,\n    }\n}\n"
    ]
  end

  defp enums_file(model) do
    [
      "//! The schema's enum vocabularies. Each is closed: a value outside it is a decode error, because the `ready` handshake requires both sides to speak the same protocol version.\n\n",
      Enum.map(model.enums, &enum_block/1)
    ]
  end

  defp enum_block(enum) do
    type = pascal(enum["name"])
    repr = enum["repr"]
    values = enum["values"]
    default = Map.get(enum, "default") || hd(values)["name"]

    [
      "/// The `#{enum["name"]}` vocabulary, sent as a #{repr}.\n",
      "#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]\n",
      "pub enum #{type} {\n",
      Enum.map(values, fn v ->
        [
          if(v["name"] == default, do: "    #[default]\n", else: ""),
          "    #{variant_name(v["name"])},\n"
        ]
      end),
      "}\n\n",
      "impl #{type} {\n",
      "    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.\n",
      "    pub fn from_wire(raw: #{repr}) -> Option<#{type}> {\n        match raw {\n",
      Enum.map(
        values,
        &"            #{&1["value"]} => Some(#{type}::#{variant_name(&1["name"])}),\n"
      ),
      "            _ => None,\n        }\n    }\n\n",
      "    /// The value's wire byte.\n",
      "    pub fn to_wire(self) -> #{repr} {\n        match self {\n",
      Enum.map(values, &"            #{type}::#{variant_name(&1["name"])} => #{&1["value"]},\n"),
      "        }\n    }\n}\n\n"
    ]
  end

  defp messages_file(model) do
    [
      "//! One plain struct per schema structure, described section and described opcode.\n\n",
      "#[allow(unused_imports)]\nuse super::enums::*;\n\n",
      Enum.map(model.structures, fn s ->
        struct_block(pascal(s["name"]), "The `#{s["name"]}` structure.", all_fields(s))
      end),
      Enum.map(inline_sections(model), fn s ->
        struct_block(
          section_struct(s),
          "Section #{s["id"]} (`#{s["name"]}`) of `#{s["opcode"]}`.",
          all_fields(s)
        )
      end),
      Enum.map(model.command_fields, fn cf ->
        doc =
          if prefix?(cf),
            do:
              "The leading fields of the `#{cf["opcode"]}` command; the rest is decoded by hand in `crate::hand::#{cf["opcode"]}`.",
            else: "The `#{cf["opcode"]}` command."

        struct_block(cf_type(cf), doc, all_fields(cf))
      end),
      Enum.map(generated_sectioned(model), &sectioned_struct_block(model, &1))
    ]
  end

  defp prefix?(cf), do: Map.get(cf, "prefix", false) == true

  # The record type and decoder name of a command_fields entry.
  # A prefix entry is named apart from the whole command its hand-written module decodes.
  defp cf_type(cf), do: pascal(cf["opcode"]) <> if(prefix?(cf), do: "Prefix", else: "")
  defp cf_fn(cf), do: cf["opcode"] <> if(prefix?(cf), do: "_prefix", else: "")

  defp struct_block(type, doc, fields) do
    [
      "/// #{doc}\n",
      "#[derive(Clone, Debug, Default, PartialEq, Eq)]\n",
      "pub struct #{type} {\n",
      Enum.map(fields, &"    pub #{field_ident(&1["name"])}: #{rust_type(&1)},\n"),
      "}\n\n"
    ]
  end

  defp sectioned_struct_block(model, op) do
    [
      "/// The `#{op["name"]}` command (#{hex(op["value"])}). A section the frame did not send is `None`.\n",
      "#[derive(Clone, Debug, Default, PartialEq, Eq)]\n",
      "pub struct #{pascal(op["name"])} {\n",
      Enum.map(opcode_sections(model, op["name"]), fn s ->
        "    pub #{field_ident(s["name"])}: Option<#{section_type(s)}>,\n"
      end),
      "}\n\n"
    ]
  end

  defp section_type(section) do
    if counted_section?(section),
      do: "Vec<#{rust_type(element_field(section["element"]))}>",
      else: section_struct(section)
  end

  # ── Decode ────────────────────────────────────────────────────────────────

  defp decode_file(model) do
    {arrays, enums} = helpers_needed(model)
    into_arrays = model |> repeatable_array_keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    [
      "//! Decoders for every schema structure, described section and described opcode body. Each reads from a `Cursor` and returns a `codec::ErrorKind`; `command::decode_command` adds the opcode and offset.\n\n",
      "#[allow(unused_imports)]\nuse super::enums::*;\n",
      "use super::messages::*;\n",
      "#[allow(unused_imports)]\nuse crate::codec::{Cursor, ErrorKind};\n",
      if(generated_sectioned(model) == [], do: "", else: "use crate::framing;\n"),
      "\n",
      Enum.map(enums, &enum_reader(Enum.find(model.enums, fn e -> e["name"] == &1 end))),
      Enum.map(arrays, &array_reader(&1, model.smap)),
      Enum.map(into_arrays, &array_into_reader(&1, model.smap)),
      Enum.map(model.structures, &record_decoder("decode_#{&1["name"]}", pascal(&1["name"]), &1)),
      Enum.map(described_sections(model), fn s ->
        if counted_section?(s) do
          field = %{
            "type" => "counted_array",
            "count_type" => s["count_type"] || "u16",
            "element" => s["element"]
          }

          [
            "/// Section #{s["id"]} (`#{s["name"]}`) of `#{s["opcode"]}`.\n",
            "pub fn decode_#{s["opcode"]}_#{s["name"]}(cursor: &mut Cursor<'_>) -> Result<#{section_type(s)}, ErrorKind> {\n",
            "    #{read_expr(field)}\n}\n\n"
          ]
        else
          record_decoder("decode_#{s["opcode"]}_#{s["name"]}", section_struct(s), s)
        end
      end),
      Enum.map(model.command_fields, &record_decoder("decode_#{cf_fn(&1)}", cf_type(&1), &1)),
      Enum.map(generated_sectioned(model), &sectioned_decoder(model, &1))
    ]
  end

  # Every (count type, element) array and every enum some field reads, so each gets one shared reader and writer.
  defp helpers_needed(model) do
    entries = model.structures ++ described_sections(model) ++ model.command_fields

    section_arrays =
      model
      |> described_sections()
      |> Enum.filter(&counted_section?/1)
      |> Enum.map(&{&1["count_type"] || "u16", &1["element"]})

    fields = Enum.flat_map(entries, &all_fields/1)

    arrays =
      fields
      |> Enum.filter(&(&1["type"] == "counted_array"))
      |> Enum.map(&{&1["count_type"], &1["element"]})
      |> Kernel.++(section_arrays)
      |> Enum.uniq()
      |> Enum.sort()

    enums =
      fields
      |> Enum.filter(&(&1["type"] == "enum"))
      |> Enum.map(& &1["enum"])
      |> Enum.uniq()
      |> Enum.sort()

    {arrays, enums}
  end

  defp array_fn({count_type, element}), do: "array_#{count_type}_#{element}"

  defp enum_reader(enum) do
    type = pascal(enum["name"])
    repr = enum["repr"]

    [
      "fn read_#{enum["name"]}(cursor: &mut Cursor<'_>) -> Result<#{type}, ErrorKind> {\n",
      "    let raw = match cursor.read_#{repr}() {\n        Ok(v) => v,\n        Err(e) => return Err(e),\n    };\n",
      "    match #{type}::from_wire(raw) {\n        Some(v) => Ok(v),\n        None => {\n",
      "            cursor.pos -= #{@primitive_sizes[repr]};\n            Err(ErrorKind::UnknownEnumValue)\n        }\n    }\n}\n\n"
    ]
  end

  defp repeatable_array_keys(model) do
    model
    |> generated_sectioned()
    |> Enum.flat_map(fn op ->
      for s <- opcode_sections(model, op["name"]), repeatable?(s) do
        {framing(op), {s["count_type"] || "u16", s["element"]}}
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp array_window_check(elem, smap) do
    case min_size(elem, smap) do
      0 ->
        ""

      1 ->
        "    if count > cursor.remaining() {\n        return Err(ErrorKind::CountExceedsWindow);\n    }\n"

      n ->
        "    if count > cursor.remaining() / #{n} {\n        return Err(ErrorKind::CountExceedsWindow);\n    }\n"
    end
  end

  defp array_reader({count_type, element} = key, smap) do
    elem = element_field(element)

    [
      "fn read_#{array_fn(key)}(cursor: &mut Cursor<'_>) -> Result<Vec<#{rust_type(elem)}>, ErrorKind> {\n",
      "    let count = match cursor.read_#{count_type}() {\n        Ok(v) => v as usize,\n        Err(e) => return Err(e),\n    };\n",
      array_window_check(elem, smap),
      "    let mut items = Vec::new();\n    let mut index = 0;\n    while index < count {\n",
      "        match #{read_expr(elem)} {\n            Ok(v) => items.push(v),\n            Err(e) => return Err(e),\n        }\n",
      "        index += 1;\n    }\n    Ok(items)\n}\n\n"
    ]
  end

  defp array_into_reader({count_type, element} = key, smap) do
    elem = element_field(element)

    [
      "fn read_#{array_fn(key)}_into(cursor: &mut Cursor<'_>, items: &mut Vec<#{rust_type(elem)}>) -> Result<(), ErrorKind> {\n",
      "    let count = match cursor.read_#{count_type}() {\n        Ok(v) => v as usize,\n        Err(e) => return Err(e),\n    };\n",
      array_window_check(elem, smap),
      "    if count > usize::MAX - items.len() {\n        return Err(ErrorKind::CountExceedsWindow);\n    }\n",
      "    let mut index = 0;\n    while index < count {\n",
      "        match #{read_expr(elem)} {\n            Ok(v) => items.push(v),\n            Err(e) => return Err(e),\n        }\n",
      "        index += 1;\n    }\n    Ok(())\n}\n\n"
    ]
  end

  defp read_expr(%{"type" => t}) when t in ~w(u8 u16 u32 u64), do: "cursor.read_#{t}()"
  defp read_expr(%{"type" => t}) when t in ~w(u24 rgb), do: "cursor.read_u24()"

  defp read_expr(%{"type" => t}) when is_map_key(@string_header_sizes, t),
    do: "cursor.read_#{t}()"

  defp read_expr(%{"type" => "enum", "enum" => name}), do: "read_#{name}(cursor)"
  defp read_expr(%{"type" => "struct", "element" => el}), do: "decode_#{el}(cursor)"

  defp read_expr(%{"type" => "counted_array", "count_type" => ct, "element" => el}),
    do: "read_#{array_fn({ct, el})}(cursor)"

  defp record_decoder(fn_name, type, entry) do
    {required, optional} = entry |> Map.get("fields", []) |> Enum.split_with(&(not optional?(&1)))
    tail = get_in(entry, ["conditional_tail", "fields"]) || []
    fields = all_fields(entry)
    param = if fields == [], do: "_cursor", else: "cursor"

    [
      "/// Decodes one `#{type}`.\n",
      "pub fn #{fn_name}(#{param}: &mut Cursor<'_>) -> Result<#{type}, ErrorKind> {\n",
      Enum.map(required, fn f ->
        "    let #{local(f["name"])} = match #{read_expr(f)} {\n        Ok(v) => v,\n        Err(e) => return Err(e),\n    };\n"
      end),
      Enum.map(
        optional ++ tail,
        &"    let mut #{local(&1["name"])}: #{rust_type(&1)} = #{zero(&1)};\n"
      ),
      optional_cascade(optional, "    "),
      tail_block(entry, tail),
      "    Ok(#{type} {\n",
      Enum.map(fields, &"        #{field_ident(&1["name"])}: #{local(&1["name"])},\n"),
      "    })\n}\n\n"
    ]
  end

  # Optional trailing fields are read only while the body has room for them.
  # The first one that does not fit, and every one after it, keeps its zero value.
  defp optional_cascade([], _indent), do: []

  defp optional_cascade([field | rest], indent) do
    name = local(field["name"])
    inner = indent <> "        "

    [
      "#{indent}let #{name}_mark = cursor.pos;\n",
      "#{indent}match #{read_expr(field)} {\n",
      "#{indent}    Ok(v) => {\n",
      "#{inner}#{name} = v;\n",
      optional_cascade(rest, inner),
      "#{indent}    }\n",
      "#{indent}    Err(ErrorKind::UnexpectedEnd) => cursor.pos = #{name}_mark,\n",
      "#{indent}    Err(e) => return Err(e),\n",
      "#{indent}}\n"
    ]
  end

  defp tail_block(_entry, []), do: []

  defp tail_block(entry, tail) do
    [
      "    if #{guard(entry, &local/1)} {\n",
      Enum.map(tail, fn f ->
        "        #{local(f["name"])} = match #{read_expr(f)} {\n            Ok(v) => v,\n            Err(e) => return Err(e),\n        };\n"
      end),
      "    }\n"
    ]
  end

  defp guard(entry, rename) do
    Enum.reduce(Map.get(entry, "fields", []), entry["conditional_tail"]["guard"], fn f, acc ->
      Regex.replace(~r/\b#{Regex.escape(f["name"])}\b/, acc, rename.(f["name"]))
    end)
  end

  # The loop calls one helper per section, so it returns early at most once; the
  # helper holds the `match id` and the trailing-bytes check. Aeneas translates
  # that shape (#5461).
  defp sectioned_decoder(model, op) do
    name = op["name"]
    type = pascal(name)
    wide = framing(op) == :sectioned32

    [
      "/// Decodes the body of one `#{name}` command: a section count, then its sections. A section id the schema does not have is skipped.\n",
      "pub fn decode_#{name}(cursor: &mut Cursor<'_>) -> Result<#{type}, ErrorKind> {\n",
      "    let section_count = match cursor.read_u8() {\n        Ok(v) => v,\n        Err(e) => return Err(e),\n    };\n",
      "    let mut message = #{type}::default();\n",
      "    let mut index = 0;\n    while index < section_count {\n",
      "        match decode_#{name}_section(cursor, &mut message) {\n            Ok(()) => {}\n            Err(e) => return Err(e),\n        }\n",
      "        index += 1;\n    }\n    Ok(message)\n}\n\n",
      "/// Reads one section of a `#{name}` command into `message`. On an error `cursor.pos` is where the section's decoder stopped.\n",
      "fn decode_#{name}_section(cursor: &mut Cursor<'_>, message: &mut #{type}) -> Result<(), ErrorKind> {\n",
      "    let (id, mut section) = match framing::next_section(cursor, #{wide}) {\n        Ok(v) => v,\n        Err(e) => return Err(e),\n    };\n",
      "    let end = section.bytes.len();\n",
      "    match id {\n",
      Enum.map(opcode_sections(model, name), fn s ->
        ident = field_ident(s["name"])

        if repeatable?(s) do
          key = {s["count_type"] || "u16", s["element"]}

          [
            "        #{s["id"]} => match &mut message.#{ident} {\n",
            "            Some(existing) => match read_#{array_fn(key)}_into(&mut section, existing) {\n",
            "                Ok(()) => {}\n",
            "                Err(e) => {\n                    cursor.pos = section.pos;\n                    return Err(e);\n                }\n",
            "            },\n",
            "            None => match decode_#{name}_#{s["name"]}(&mut section) {\n",
            "                Ok(v) => message.#{ident} = Some(v),\n",
            "                Err(e) => {\n                    cursor.pos = section.pos;\n                    return Err(e);\n                }\n",
            "            },\n",
            "        },\n"
          ]
        else
          [
            "        #{s["id"]} => match decode_#{name}_#{s["name"]}(&mut section) {\n",
            "            Ok(v) => message.#{ident} = Some(v),\n",
            "            Err(e) => {\n                cursor.pos = section.pos;\n                return Err(e);\n            }\n",
            "        },\n"
          ]
        end
      end),
      "        _ => section.pos = end,\n    }\n",
      "    if section.pos != end {\n        cursor.pos = section.pos;\n        return Err(ErrorKind::TrailingBytes);\n    }\n",
      "    Ok(())\n}\n\n"
    ]
  end

  # ── Encode ────────────────────────────────────────────────────────────────

  defp encode_file(model) do
    {arrays, _enums} = helpers_needed(model)
    chunks = repeatable_array_keys(model)

    [
      "//! Encoders, the mirror of `decode`: each writes the bytes its decoder reads. Optional trailing fields are always written.\n\n",
      "#[allow(unused_imports)]\nuse super::enums::*;\n",
      "use super::messages::*;\n",
      "#[allow(unused_imports)]\nuse crate::codec::{\n    patch_len16, patch_len32, write_count_u16, write_count_u32, write_count_u8, write_string16, write_string32, write_string8, write_u16, write_u24, write_u32, write_u64, TooLarge,\n};\n\n",
      Enum.map(arrays, &array_writer/1),
      size_helpers(chunks, model.smap),
      Enum.map(chunks, &chunk_writer(&1, model.smap)),
      Enum.map(model.structures, &record_encoder("encode_#{&1["name"]}", pascal(&1["name"]), &1)),
      Enum.map(described_sections(model), fn s ->
        if counted_section?(s) do
          key = {s["count_type"] || "u16", s["element"]}

          [
            "/// Section #{s["id"]} (`#{s["name"]}`) of `#{s["opcode"]}`.\n",
            "pub fn encode_#{s["opcode"]}_#{s["name"]}(value: &[#{rust_type(element_field(s["element"]))}], out: &mut Vec<u8>) -> Result<(), TooLarge> {\n",
            "    write_#{array_fn(key)}(out, value)\n}\n\n"
          ]
        else
          record_encoder("encode_#{s["opcode"]}_#{s["name"]}", section_struct(s), s)
        end
      end),
      Enum.map(model.command_fields, &record_encoder("encode_#{cf_fn(&1)}", cf_type(&1), &1)),
      Enum.map(generated_sectioned(model), &sectioned_encoder(model, &1))
    ]
  end

  defp array_writer({count_type, element} = key) do
    elem = element_field(element)

    [
      "fn write_#{array_fn(key)}(out: &mut Vec<u8>, items: &[#{rust_type(elem)}]) -> Result<(), TooLarge> {\n",
      "    match write_count_#{count_type}(out, items.len()) {\n        Ok(()) => {}\n        Err(e) => return Err(e),\n    }\n",
      "    let mut index = 0;\n    while index < items.len() {\n",
      write_stmt(elem, "items[index]", "        "),
      "        index += 1;\n    }\n    Ok(())\n}\n\n"
    ]
  end

  # Measure only variable-size elements. Fixed-size elements need neither a
  # sizing pass nor an intermediate encoded buffer.
  defp size_helpers(chunks, smap) do
    chunks
    |> Enum.flat_map(fn {_, {_, element}} -> size_dependencies(element_field(element), smap) end)
    |> Enum.uniq()
    |> Enum.map(&size_helper(&1, smap))
  end

  defp size_dependencies(field, smap) do
    case {fixed_size(field, smap), field} do
      {size, _} when is_integer(size) ->
        []

      {nil, %{"type" => "struct", "element" => element}} ->
        [
          {:record, element}
          | Enum.flat_map(all_fields(smap[element]), &size_dependencies(&1, smap))
        ]

      {nil, %{"type" => "counted_array", "count_type" => ct, "element" => el}} ->
        [{:array, {ct, el}} | size_dependencies(element_field(el), smap)]

      {nil, %{"type" => type}} when is_map_key(@string_header_sizes, type) ->
        [:bytes]
    end
  end

  defp size_helper(:bytes, _smap) do
    """
    fn remaining_string(remaining: usize, header: usize, size: usize) -> Result<usize, TooLarge> {
        if header > remaining || size > remaining - header {
            return Err(TooLarge);
        }
        Ok(remaining - header - size)
    }

    """
  end

  defp size_helper({:record, element}, smap) do
    record = smap[element]
    tail = get_in(record, ["conditional_tail", "fields"]) || []

    [
      "fn remaining_#{element}(value: &#{pascal(element)}, remaining: usize) -> Result<usize, TooLarge> {\n",
      size_fields(record["fields"], "    ", smap),
      if tail == [] do
        []
      else
        [
          "    if #{guard(record, &"value.#{field_ident(&1)}")} {\n",
          size_fields(tail, "        ", smap),
          "        return Ok(remaining);\n    }\n"
        ]
      end,
      "    Ok(remaining)\n}\n\n"
    ]
  end

  defp size_helper({:array, {ct, el} = key}, smap) do
    elem = element_field(el)

    [
      "fn remaining_#{array_fn(key)}(value: &[#{rust_type(elem)}], remaining: usize) -> Result<usize, TooLarge> {\n",
      spend(@primitive_sizes[ct], "    "),
      case fixed_size(elem, smap) do
        0 ->
          "    let _ = value;\n"

        size when is_integer(size) ->
          limit = if size == 1, do: "remaining", else: "remaining / #{size}"
          bytes = if size == 1, do: "value.len()", else: "value.len() * #{size}"

          "    if value.len() > #{limit} {\n        return Err(TooLarge);\n    }\n    let remaining = remaining - #{bytes};\n"

        nil ->
          [
            "    let mut remaining = remaining;\n    let mut index = 0;\n    while index < value.len() {\n",
            spend_var(elem, "value[index]", "        ", "remaining ="),
            "        index += 1;\n    }\n"
          ]
      end,
      "    Ok(remaining)\n}\n\n"
    ]
  end

  defp size_fields(fields, indent, smap) do
    fields
    |> Enum.chunk_by(&is_integer(fixed_size(&1, smap)))
    |> Enum.map(fn [first | _] = group ->
      case fixed_size(first, smap) do
        nil ->
          Enum.map(
            group,
            &spend_var(&1, "value.#{field_ident(&1["name"])}", indent, "let remaining =")
          )

        _ ->
          group |> Enum.map(&fixed_size(&1, smap)) |> Enum.sum() |> spend(indent)
      end
    end)
  end

  defp spend(0, _indent), do: []

  defp spend(size, indent) do
    "#{indent}if #{size} > remaining {\n#{indent}    return Err(TooLarge);\n#{indent}}\n#{indent}let remaining = remaining - #{size};\n"
  end

  defp spend_var(field, value, indent, bind) do
    call = size_call(field, value, "&")

    "#{indent}#{bind} match #{call} {\n#{indent}    Ok(n) => n,\n#{indent}    Err(e) => return Err(e),\n#{indent}};\n"
  end

  defp size_call(%{"type" => "struct", "element" => el}, value, borrow),
    do: "remaining_#{el}(#{borrow}#{value}, remaining)"

  defp size_call(
         %{"type" => "counted_array", "count_type" => ct, "element" => el},
         value,
         borrow
       ),
       do: "remaining_#{array_fn({ct, el})}(#{borrow}#{value}, remaining)"

  defp size_call(%{"type" => type}, value, _borrow) when is_map_key(@string_header_sizes, type),
    do: "remaining_string(remaining, #{@string_header_sizes[type]}, #{value}.len())"

  defp chunk_fn(framing, key), do: "#{array_fn(key)}_#{framing}"

  defp chunk_writer({framing, {ct, el} = key}, smap) do
    wide = framing == :sectioned32
    {len_bytes, patch} = section_length(wide)
    elem = element_field(el)
    type = rust_type(elem)
    name = chunk_fn(framing, key)
    body_bytes = wire_max(len_bytes) - @primitive_sizes[ct]
    count_max = wire_max(@primitive_sizes[ct])

    [
      "/// Writes a present array as consecutive sections, even when it is empty.\n",
      "fn write_#{name}_chunks(items: &[#{type}], out: &mut Vec<u8>, id: u8, available: u8) -> Result<u8, TooLarge> {\n",
      "    let mut start = 0;\n    let mut chunks = 0;\n",
      "    while start < items.len() || chunks == 0 {\n",
      "        match write_#{name}_chunk(items, out, id, start, chunks < available) {\n",
      "            Ok(end) => start = end,\n            Err(e) => return Err(e),\n        }\n",
      "        chunks += 1;\n    }\n    Ok(chunks)\n}\n\n",
      "fn write_#{name}_chunk(items: &[#{type}], out: &mut Vec<u8>, id: u8, start: usize, has_slot: bool) -> Result<usize, TooLarge> {\n",
      "    if !has_slot {\n        return Err(TooLarge);\n    }\n",
      chunk_end(name, elem, smap, body_bytes, count_max),
      "    out.push(id);\n    let at = out.len();\n",
      section_placeholder(len_bytes, "    "),
      "    match write_#{array_fn(key)}(out, &items[start..end]) {\n",
      "        Ok(()) => {}\n        Err(e) => return Err(e),\n    }\n",
      "    match #{patch}(out, at) {\n        Ok(()) => Ok(end),\n        Err(e) => Err(e),\n    }\n}\n\n",
      chunk_measure(name, elem, smap, body_bytes, count_max)
    ]
  end

  defp chunk_end(name, elem, smap, body_bytes, count_max) do
    case fixed_size(elem, smap) do
      nil ->
        [
          "    let end = measure_#{name}(items, start);\n",
          "    if end == start && start < items.len() {\n        return Err(TooLarge);\n    }\n"
        ]

      size when size > body_bytes ->
        "    if start < items.len() {\n        return Err(TooLarge);\n    }\n    let end = start;\n"

      size ->
        max_items = if size == 0, do: count_max, else: min(count_max, div(body_bytes, size))

        "    let left = items.len() - start;\n    let end = if left > #{max_items} { start + #{max_items} } else { items.len() };\n"
    end
  end

  defp chunk_measure(name, elem, smap, body_bytes, count_max) do
    if is_nil(fixed_size(elem, smap)) do
      [
        "fn measure_#{name}(items: &[#{rust_type(elem)}], start: usize) -> usize {\n",
        "    let mut end = start;\n    let mut remaining = #{body_bytes};\n",
        "    while end < items.len() && end - start < #{count_max} {\n",
        "        remaining = match #{size_call(elem, "items[end]", "&")} {\n",
        "            Ok(n) => n,\n            Err(_) => return end,\n        };\n",
        "        end += 1;\n    }\n    end\n}\n\n"
      ]
    else
      []
    end
  end

  defp wire_max(bytes), do: Integer.pow(256, bytes) - 1

  defp write_stmt(field, value, indent) do
    case write_call(field, value) do
      {:infallible, call} ->
        "#{indent}#{call};\n"

      {:fallible, call} ->
        "#{indent}match #{call} {\n#{indent}    Ok(()) => {}\n#{indent}    Err(e) => return Err(e),\n#{indent}}\n"
    end
  end

  defp write_call(%{"type" => "u8"}, v), do: {:infallible, "out.push(#{v})"}

  defp write_call(%{"type" => t}, v) when t in ~w(u16 u32 u64),
    do: {:infallible, "write_#{t}(out, #{v})"}

  defp write_call(%{"type" => t}, v) when t in ~w(u24 rgb),
    do: {:fallible, "write_u24(out, #{v})"}

  defp write_call(%{"type" => t}, v) when is_map_key(@string_header_sizes, t),
    do: {:fallible, "write_#{t}(out, &#{v})"}

  defp write_call(%{"type" => "enum", "repr" => "u8"}, v),
    do: {:infallible, "out.push(#{v}.to_wire())"}

  defp write_call(%{"type" => "enum", "repr" => repr}, v),
    do: {:infallible, "write_#{repr}(out, #{v}.to_wire())"}

  defp write_call(%{"type" => "struct", "element" => el}, v),
    do: {:fallible, "encode_#{el}(&#{v}, out)"}

  defp write_call(%{"type" => "counted_array", "count_type" => ct, "element" => el}, v),
    do: {:fallible, "write_#{array_fn({ct, el})}(out, &#{v})"}

  defp record_encoder(fn_name, type, entry) do
    base = Map.get(entry, "fields", [])
    tail = get_in(entry, ["conditional_tail", "fields"]) || []
    param = if base == [] and tail == [], do: "_value", else: "value"
    out = if base == [] and tail == [], do: "_out", else: "out"

    [
      "/// Encodes one `#{type}`.\n",
      "pub fn #{fn_name}(#{param}: &#{type}, #{out}: &mut Vec<u8>) -> Result<(), TooLarge> {\n",
      Enum.map(base, &write_stmt(&1, "value.#{field_ident(&1["name"])}", "    ")),
      case tail do
        [] ->
          []

        _ ->
          [
            "    if #{guard(entry, &"value.#{field_ident(&1)}")} {\n",
            Enum.map(tail, &write_stmt(&1, "value.#{field_ident(&1["name"])}", "        ")),
            "    }\n"
          ]
      end,
      "    Ok(())\n}\n\n"
    ]
  end

  # One helper per section writes it when present and returns how many sections it
  # wrote, so the encoder is a straight run of calls rather than a run of `if let`
  # blocks, each of which doubles the code Aeneas extracts (#5461).
  defp sectioned_encoder(model, op) do
    name = op["name"]
    sections = opcode_sections(model, name)
    framed = framing(op)
    chunked = Enum.any?(sections, &repeatable?/1)

    [
      "/// Encodes the body of one `#{name}` command, its sections in id order.\n",
      "pub fn encode_#{name}(value: &#{pascal(name)}, out: &mut Vec<u8>) -> Result<(), TooLarge> {\n",
      "    let count_at = out.len();\n    out.push(0);\n    let mut count: u8 = 0;\n",
      Enum.map(sections, &section_writer_call(name, &1, chunked)),
      "    out[count_at] = count;\n    Ok(())\n}\n\n",
      Enum.map(sections, &section_writer(name, framed, &1))
    ]
  end

  defp section_writer_call(name, s, chunked) do
    writer = "encode_#{name}_#{s["name"]}_section"
    args = "&value.#{field_ident(s["name"])}, out"

    cond do
      repeatable?(s) ->
        "    count += match #{writer}(#{args}, u8::MAX - count) {\n        Ok(n) => n,\n        Err(e) => return Err(e),\n    };\n"

      chunked ->
        "    count += match #{writer}(#{args}) {\n        Ok(n) if n <= u8::MAX - count => n,\n        Ok(_) => return Err(TooLarge),\n        Err(e) => return Err(e),\n    };\n"

      true ->
        "    count += match #{writer}(#{args}) {\n        Ok(n) => n,\n        Err(e) => return Err(e),\n    };\n"
    end
  end

  defp section_writer(name, framing, s) do
    if repeatable?(s) do
      key = {s["count_type"] || "u16", s["element"]}

      [
        "/// Writes the present `#{s["name"]}` array in bounded sections, within the remaining section count.\n",
        "fn encode_#{name}_#{s["name"]}_section(value: &Option<#{section_type(s)}>, out: &mut Vec<u8>, available: u8) -> Result<u8, TooLarge> {\n",
        "    match value {\n",
        "        Some(items) => write_#{chunk_fn(framing, key)}_chunks(items, out, #{s["id"]}, available),\n",
        "        None => Ok(0),\n    }\n}\n\n"
      ]
    else
      single_section_writer(name, framing, s)
    end
  end

  defp single_section_writer(name, framing, s) do
    {len_bytes, patch} = section_length(framing == :sectioned32)

    [
      "/// Writes section #{s["id"]} (`#{s["name"]}`) of a `#{name}` command when it is present, and returns how many sections it wrote.\n",
      "fn encode_#{name}_#{s["name"]}_section(value: &Option<#{section_type(s)}>, out: &mut Vec<u8>) -> Result<u8, TooLarge> {\n",
      "    match value {\n",
      "        Some(section) => {\n",
      "            out.push(#{s["id"]});\n            let at = out.len();\n",
      section_placeholder(len_bytes, "            "),
      "            match encode_#{name}_#{s["name"]}(section, out) {\n                Ok(()) => {}\n                Err(e) => return Err(e),\n            }\n",
      "            match #{patch}(out, at) {\n                Ok(()) => Ok(1),\n                Err(e) => Err(e),\n            }\n",
      "        }\n        None => Ok(0),\n    }\n}\n\n"
    ]
  end

  defp section_length(false), do: {2, "patch_len16"}
  defp section_length(true), do: {4, "patch_len32"}

  defp section_placeholder(bytes, indent) do
    zeroes = Enum.map_join(1..bytes, ", ", fn _ -> "0" end)
    "#{indent}out.extend_from_slice(&[#{zeroes}]);\n"
  end

  # ── Command ───────────────────────────────────────────────────────────────

  # Count text using the same schema that gives generated commands ownership of the bytes. Hand-written commands keep their own accounting.
  defp command_text_bytes(model, op) do
    name = op["name"]

    count =
      case model.cf_by_opcode[name] do
        nil ->
          opcode_sections(model, name)
          |> Enum.flat_map(fn section ->
            field = counted_section_field(section)
            value = "section"

            terms =
              if counted_section?(section),
                do: text_bytes(field, value, model.smap),
                else: record_text_bytes(all_fields(section), value, model.smap)

            case terms do
              [] ->
                []

              terms ->
                [
                  "value.#{field_ident(section["name"])}.as_ref().map_or(0, |section| #{sum_text_bytes(terms)})"
                ]
            end
          end)

        record ->
          record_text_bytes(all_fields(record), "value", model.smap)
      end

    case count do
      [] ->
        []

      terms ->
        "            $crate::Command::#{pascal(name)}(value) => #{sum_text_bytes(terms)},\n"
    end
  end

  defp counted_section_field(section),
    do: %{"type" => "counted_array", "element" => section["element"]}

  defp record_text_bytes(fields, value, structures) do
    Enum.flat_map(fields, fn field ->
      text_bytes(field, "#{value}.#{field_ident(field["name"])}", structures)
    end)
  end

  defp text_bytes(%{"type" => t}, value, _structures) when is_map_key(@string_header_sizes, t),
    do: ["#{value}.len()"]

  defp text_bytes(%{"type" => "struct", "element" => element}, value, structures),
    do: record_text_bytes(all_fields(Map.fetch!(structures, element)), value, structures)

  defp text_bytes(%{"type" => "counted_array", "element" => element}, value, structures) do
    case text_bytes(element_field(element), "entry", structures) do
      [] ->
        []

      terms ->
        [
          "#{value}.iter().map(|entry| #{sum_text_bytes(terms)}).fold(0usize, usize::saturating_add)"
        ]
    end
  end

  defp text_bytes(_field, _value, _structures), do: []

  defp sum_text_bytes([first | rest]),
    do: Enum.reduce(rest, first, fn term, total -> "#{total}.saturating_add(#{term})" end)

  defp command_file(model) do
    custom_ops = Enum.filter(model.b2f, &(framing(&1) == :custom))

    [
      "//! `Command`, with a variant for every `beam_to_frontend` opcode, and the functions that decode, size and encode one command.\n\n",
      "use super::{decode, encode, messages, opcodes};\n",
      "use crate::codec::{Cursor, DecodeError, EncodeError, EncodeErrorKind, ErrorKind};\n",
      "use crate::framing::{self, Framing};\n",
      "use crate::hand;\n\n",
      "/// One decoded command. An opcode whose decoder is hand-written carries its module's type; until that decoder lands, decoding it returns `ErrorKind::NotDecodedYet`.\n",
      "#[derive(Clone, Debug, PartialEq, Eq)]\n",
      "#[allow(clippy::large_enum_variant)]\n",
      "pub enum Command {\n",
      Enum.map(model.b2f, fn op ->
        "    /// `#{op["name"]}` (#{hex(op["value"])}).\n    #{pascal(op["name"])}(#{payload_type(model, op)}),\n"
      end),
      "}\n\n",
      "impl Command {\n",
      "    /// The command's opcode.\n    pub fn opcode(&self) -> u8 {\n        match self {\n",
      Enum.map(
        model.b2f,
        &"            Command::#{pascal(&1["name"])}(_) => opcodes::#{const_name(&1["name"])},\n"
      ),
      "        }\n    }\n\n",
      "    /// The schema name of the command's opcode.\n    pub fn name(&self) -> &'static str {\n        match self {\n",
      Enum.map(
        model.b2f,
        &"            Command::#{pascal(&1["name"])}(_) => \"#{&1["name"]}\",\n"
      ),
      "        }\n    }\n}\n\n",
      "// Expand in the model crate, outside the wire crate's proved decoder and encoder code.\n",
      "/// Counts owned text in schema-decoded fields, including nested records and sections. Hand-decoded commands return zero and must be accounted for by their caller.\n",
      "#[macro_export]\nmacro_rules! schema_text_bytes {\n    ($command:expr) => {\n        match $command {\n",
      Enum.map(generated_ops(model), &command_text_bytes(model, &1)),
      "            _ => 0,\n        }\n    };\n}\n\n",
      "fn fail(opcode: u8, offset: usize, kind: ErrorKind) -> DecodeError {\n    DecodeError {\n        opcode: Some(opcode),\n        offset,\n        kind,\n    }\n}\n\n",
      "fn finish(command: Command, opcode: u8, body: &Cursor<'_>) -> Result<(Command, usize), DecodeError> {\n",
      "    if body.pos == body.bytes.len() {\n        Ok((command, body.pos))\n    } else {\n        Err(fail(opcode, body.pos, ErrorKind::TrailingBytes))\n    }\n}\n\n",
      "/// Decodes the command that starts at `offset` in `packet`, and returns it with the offset where it ends.\n",
      "pub fn decode_command(packet: &[u8], offset: usize) -> Result<(Command, usize), DecodeError> {\n",
      opcode_head(),
      "    match opcode {\n",
      Enum.map(
        model.b2f,
        &"        opcodes::#{const_name(&1["name"])} => decode_#{&1["name"]}_command(packet, offset, opcode),\n"
      ),
      "        _ => Err(fail(opcode, offset, ErrorKind::UnknownOpcode)),\n    }\n}\n\n",
      Enum.map(model.b2f, &decode_arm(model, &1)),
      "/// The offset where the command that starts at `offset` in `packet` ends. A custom-framed opcode is sized by its decoder or, until that lands, by its hand-written `size`.\n",
      "pub fn command_end(packet: &[u8], offset: usize) -> Result<usize, DecodeError> {\n",
      opcode_head(),
      "    match opcode {\n",
      Enum.map(custom_ops, &size_arm(model, &1)),
      "        _ => match opcodes::framing_of(opcode) {\n",
      "            Some(f) => framing::known_end(packet, offset, opcode, f),\n",
      "            // GUI_PROTOCOL.md: an unknown opcode at or above 0x90 carries a u16 length, so it can be skipped.\n",
      "            None if opcode >= 0x90 => framing::known_end(packet, offset, opcode, Framing::Len16),\n",
      "            None => Err(fail(opcode, offset, ErrorKind::UnknownOpcode)),\n",
      "        },\n    }\n}\n\n",
      "fn too_large(opcode: u8, offset: usize) -> EncodeError {\n    EncodeError {\n        opcode,\n        offset,\n        kind: EncodeErrorKind::TooLarge,\n    }\n}\n\n",
      "/// Appends one whole command, opcode and framing included.\n",
      "pub fn encode_command(command: &Command, out: &mut Vec<u8>) -> Result<(), EncodeError> {\n",
      "    let start = out.len();\n",
      "    let opcode = command.opcode();\n",
      "    match command {\n",
      Enum.map(generated_ops(model), &encode_arm/1),
      "        _ => Err(EncodeError {\n            opcode,\n            offset: start,\n            kind: EncodeErrorKind::NotEncodedYet,\n        }),\n",
      "    }\n}\n"
    ]
  end

  defp opcode_head do
    "    let mut head = Cursor {\n        bytes: packet,\n        pos: offset,\n    };\n" <>
      "    let opcode = match head.read_u8() {\n        Ok(v) => v,\n        Err(kind) => {\n            return Err(DecodeError {\n                opcode: None,\n                offset,\n                kind,\n            })\n        }\n    };\n"
  end

  defp payload_type(model, op) do
    if MapSet.member?(model.generated, op["name"]),
      do: "messages::#{pascal(op["name"])}",
      else: "hand::#{op["name"]}::#{pascal(op["name"])}"
  end

  defp decoder_call(model, op) do
    if MapSet.member?(model.generated, op["name"]),
      do: "decode::decode_#{op["name"]}(&mut body)",
      else: "hand::#{op["name"]}::decode(&mut body)"
  end

  # One function per opcode keeps `decode_command` a flat dispatch, which Aeneas
  # translates in a fraction of the time and memory one large body takes (#5461).
  defp decode_arm(model, op) do
    f = framing(op)
    variant = "Command::#{pascal(op["name"])}"

    head = [
      "/// Decodes the `#{op["name"]}` command whose opcode byte is at `offset` in `packet`.\n",
      "fn decode_#{op["name"]}_command(packet: &[u8], offset: usize, opcode: u8) -> Result<(Command, usize), DecodeError> {\n"
    ]

    case f do
      :custom ->
        [
          head,
          "    let mut body = Cursor {\n        bytes: packet,\n        pos: offset + 1,\n    };\n",
          "    match #{decoder_call(model, op)} {\n",
          "        Ok(message) => Ok((#{variant}(message), body.pos)),\n",
          "        Err(kind) => Err(fail(opcode, body.pos, kind)),\n    }\n}\n\n"
        ]

      _ ->
        [
          head,
          "    let end = match framing::known_end(packet, offset, opcode, #{framing_expr(f)}) {\n        Ok(v) => v,\n        Err(e) => return Err(e),\n    };\n",
          "    let mut body = Cursor {\n        bytes: &packet[..end],\n        pos: offset + #{header_len(f)},\n    };\n",
          "    match #{decoder_call(model, op)} {\n",
          "        Ok(message) => finish(#{variant}(message), opcode, &body),\n",
          "        Err(kind) => Err(fail(opcode, body.pos, kind)),\n    }\n}\n\n"
        ]
    end
  end

  # A plain match, not a closure: #5399 keeps closures out of functions the proofs will target.
  defp size_arm(model, op) do
    {call, ok} =
      if MapSet.member?(model.generated, op["name"]),
        do: {"decode::decode_#{op["name"]}(&mut body)", "Ok(_)"},
        else: {"hand::#{op["name"]}::size(&mut body)", "Ok(())"}

    [
      "        opcodes::#{const_name(op["name"])} => {\n",
      "            let mut body = Cursor {\n                bytes: packet,\n                pos: offset + 1,\n            };\n",
      "            match #{call} {\n",
      "                #{ok} => Ok(body.pos),\n",
      "                Err(kind) => Err(fail(opcode, body.pos, kind)),\n            }\n        }\n"
    ]
  end

  defp encode_arm(op) do
    f = framing(op)
    name = op["name"]

    {placeholder, patch} =
      case f do
        :len16 -> {"            out.extend_from_slice(&[0, 0]);\n", "patch_len16"}
        :len32 -> {"            out.extend_from_slice(&[0, 0, 0, 0]);\n", "patch_len32"}
        _ -> {"", nil}
      end

    [
      "        Command::#{pascal(name)}(message) => {\n",
      "            out.push(opcode);\n",
      placeholder,
      "            if encode::encode_#{name}(message, out).is_err() {\n                return Err(too_large(opcode, out.len()));\n            }\n",
      if(patch,
        do:
          "            if crate::codec::#{patch}(out, start + 1).is_err() {\n                return Err(too_large(opcode, out.len()));\n            }\n",
        else: ""
      ),
      "            Ok(())\n        }\n"
    ]
  end

  # ── Golden ────────────────────────────────────────────────────────────────

  defp golden_file(model) do
    units = golden_units(model)

    [
      "//! Test-only: decodes a cross-language golden fixture by its decoder unit name into a value keyed like the manifest, and checks that encoding the decoded value decodes to the same value.\n\n",
      "// Not every structure is a golden unit or inside one, so some of these converters are unused until a fixture needs them. They are public so a hand-written module's golden conversion can reuse them for the described parts it decodes with the generated decoders.\n#![allow(dead_code)]\n\n",
      "use super::decode::*;\nuse super::encode::*;\nuse super::messages::*;\nuse crate::codec::{Cursor, ErrorKind};\n\n",
      "/// A decoded value in the shape the manifest's JSON uses.\n",
      "#[derive(Clone, Debug, PartialEq, Eq)]\n",
      "pub enum GoldenValue {\n    Int(u64),\n    Bytes(Vec<u8>),\n    List(Vec<GoldenValue>),\n    Map(Vec<(&'static str, GoldenValue)>),\n}\n\n",
      Enum.map(model.structures, &golden_fn(&1["name"], pascal(&1["name"]), all_fields(&1))),
      Enum.map(
        inline_sections(model),
        &golden_fn("#{&1["opcode"]}_#{&1["name"]}", section_struct(&1), all_fields(&1))
      ),
      Enum.map(model.command_fields, &golden_fn(cf_fn(&1), cf_type(&1), all_fields(&1))),
      Enum.map(generated_sectioned(model), &golden_sectioned_fn(model, &1)),
      "/// Decodes `bytes` with the unit's decoder, or `None` when no generated decoder has that name.\n",
      "pub fn golden_decode(unit: &str, bytes: &[u8]) -> Option<Result<(GoldenValue, usize), ErrorKind>> {\n",
      "    let mut cursor = Cursor::new(bytes);\n    let value = match unit {\n",
      Enum.map(units, fn {unit, fn_name, kind} ->
        "        \"#{unit}\" => #{fn_name}(&mut cursor).map(|v| #{golden_of(kind)}),\n"
      end),
      "        _ => return None,\n    };\n    Some(value.map(|v| (v, cursor.pos)))\n}\n\n",
      "/// Whether encoding the unit's decoded value and decoding it again gives the same value, or `None` for an unknown unit.\n",
      "pub fn golden_roundtrip(unit: &str, bytes: &[u8]) -> Option<bool> {\n    match unit {\n",
      Enum.map(units, fn {unit, fn_name, _kind} ->
        enc = String.replace_prefix(fn_name, "decode_", "encode_")

        [
          "        \"#{unit}\" => Some(match #{fn_name}(&mut Cursor::new(bytes)) {\n",
          "            Ok(v) => {\n                let mut out = Vec::new();\n",
          "                if #{enc}(&v, &mut out).is_err() {\n                    false\n                } else {\n",
          "                    let mut again = Cursor::new(&out);\n                    #{fn_name}(&mut again) == Ok(v) && again.is_at_end()\n                }\n",
          "            }\n            Err(_) => false,\n        }),\n"
        ]
      end),
      "        _ => None,\n    }\n}\n"
    ]
  end

  # The manifest's unit names.
  # `<Opcode><Section>` names a described section and `<Opcode>Fields` a command_fields body.
  defp golden_units(model) do
    sections =
      Enum.map(described_sections(model), fn s ->
        kind =
          if counted_section?(s),
            do: {:list, element_field(s["element"])},
            else: {:struct, "#{s["opcode"]}_#{s["name"]}"}

        {pascal(s["opcode"]) <> pascal(s["name"]), "decode_#{s["opcode"]}_#{s["name"]}", kind}
      end)

    fields =
      Enum.map(model.command_fields, fn cf ->
        {pascal(cf["opcode"]) <> "Fields", "decode_#{cf_fn(cf)}", {:struct, cf_fn(cf)}}
      end)

    Enum.sort(sections ++ fields)
  end

  defp golden_of({:struct, snake}), do: "golden_#{snake}(&v)"

  defp golden_of({:list, elem}),
    do: "GoldenValue::List(v.iter().map(#{golden_elem_fn(elem)}).collect())"

  defp golden_fn(snake, type, fields) do
    param = if fields == [], do: "_value", else: "value"

    [
      "pub fn golden_#{snake}(#{param}: &#{type}) -> GoldenValue {\n",
      "    GoldenValue::Map(vec![\n",
      Enum.map(fields, fn f ->
        "        (\"#{go_field_name(f["name"])}\", #{golden_field(f, "value.#{field_ident(f["name"])}")}),\n"
      end),
      "    ])\n}\n\n"
    ]
  end

  # A sectioned command's fixture is an object keyed by section name, holding only the sections the frame sent.
  defp golden_sectioned_fn(model, op) do
    name = op["name"]
    sections = opcode_sections(model, name)
    param = if sections == [], do: "_value", else: "value"

    [
      "/// The golden value of a whole `#{name}` command: its sections that were sent, keyed by section name.\n",
      "pub fn golden_#{name}(#{param}: &#{pascal(name)}) -> GoldenValue {\n",
      "    let mut fields = Vec::new();\n",
      Enum.map(sections, fn s ->
        ident = field_ident(s["name"])

        golden =
          if counted_section?(s),
            do:
              "GoldenValue::List(section.iter().map(#{golden_elem_fn(element_field(s["element"]))}).collect())",
            else: "golden_#{s["opcode"]}_#{s["name"]}(section)"

        [
          "    if let Some(section) = &value.#{ident} {\n",
          "        fields.push((\"#{go_field_name(s["name"])}\", #{golden}));\n    }\n"
        ]
      end),
      "    GoldenValue::Map(fields)\n}\n\n"
    ]
  end

  defp golden_field(%{"type" => "u64"}, v), do: "GoldenValue::Int(#{v})"

  defp golden_field(%{"type" => t}, v) when is_map_key(@primitive_sizes, t),
    do: "GoldenValue::Int(u64::from(#{v}))"

  defp golden_field(%{"type" => t}, v) when is_map_key(@string_header_sizes, t),
    do: "GoldenValue::Bytes(#{v}.clone())"

  defp golden_field(%{"type" => "enum"}, v), do: "GoldenValue::Int(u64::from(#{v}.to_wire()))"
  defp golden_field(%{"type" => "struct", "element" => el}, v), do: "golden_#{el}(&#{v})"

  defp golden_field(%{"type" => "counted_array", "element" => el}, v),
    do: "GoldenValue::List(#{v}.iter().map(#{golden_elem_fn(element_field(el))}).collect())"

  defp golden_elem_fn(%{"type" => "u64"}), do: "|e| GoldenValue::Int(*e)"

  defp golden_elem_fn(%{"type" => t}) when is_map_key(@primitive_sizes, t),
    do: "|e| GoldenValue::Int(u64::from(*e))"

  defp golden_elem_fn(%{"type" => t}) when is_map_key(@string_header_sizes, t),
    do: "|e| GoldenValue::Bytes(e.clone())"

  defp golden_elem_fn(%{"type" => "struct", "element" => el}), do: "golden_#{el}"
end
