Code.require_file("protocol_generator/rust.ex", __DIR__)

defmodule Minga.Mix.ProtocolGenerator do
  @moduledoc """
  Generates protocol opcode artifacts from `docs/protocol_schema.toml`.

  The schema is the source of truth. Elixir and Rust consume checked-in outputs. Swift generates its ignored build inputs on demand: the opcode and GUI action constants the outbound transport and tests name, and the schema's enum vocabularies. The macOS app decodes nothing itself, because the shared Rust core decodes every packet, so no Swift decoder is generated.
  """

  @schema_path "docs/protocol_schema.toml"
  @generated_root "generated/elixir"
  @generated_elixir_path Path.join(@generated_root, "opcodes.ex")
  @generated_golden_fields_path Path.join(@generated_root, "golden_fields.ex")
  @generated_encode_path Path.join(@generated_root, "encode.ex")
  @generated_swift_path "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift"
  @generated_swift_enums_path "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolEnums.generated.swift"

  # Swift decode outputs the generator wrote before the shared Rust core decoded every command. They are ignored
  # build inputs, so a checkout still holds them, and they name types MingaProtocol no longer has.
  @retired_swift_paths [
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolConsumers.generated.swift",
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolCommandSize.generated.swift",
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolSemanticDecode.generated.swift"
  ]
  @allowed_opcode_categories [
    "input",
    "render",
    "config",
    "parser_commands",
    "parser_responses",
    "gui_chrome",
    "gui_semantic"
  ]
  @allowed_opcode_directions [
    "frontend_to_beam",
    "beam_to_frontend",
    "beam_to_parser",
    "parser_to_beam"
  ]

  @type opcode :: %{String.t() => term()}
  @type gui_action :: %{String.t() => term()}
  @type schema :: %{String.t() => term()}
  @type generated_file :: {Path.t(), String.t()}

  @spec run([String.t()]) :: :ok
  def run(args) do
    ensure_generator_deps_loaded!()

    {opts, _argv, _invalid} = OptionParser.parse(args, strict: [check: :boolean])
    schema = load_schema!()
    files = generated_files(schema)

    if Keyword.get(opts, :check, false) do
      check_files!(files)
    else
      write_files!(files)
      Enum.each(@retired_swift_paths, &File.rm_rf!/1)
    end
  end

  @doc "Swift outputs of earlier generators that `run/1` deletes, because MingaProtocol no longer compiles with them."
  @spec retired_paths() :: [Path.t()]
  def retired_paths, do: @retired_swift_paths

  @doc "Every artifact written by `run/1`."
  @spec generated_paths() :: [Path.t()]
  def generated_paths, do: Enum.map(renderers(), &elem(&1, 0))

  @spec ensure_generator_deps_loaded!() :: :ok
  defp ensure_generator_deps_loaded! do
    case Code.ensure_loaded(Toml) do
      {:module, Toml} -> :ok
      {:error, _reason} -> Mix.Task.run("deps.loadpaths", [])
    end
  end

  @doc "Loads, annotates and validates `docs/protocol_schema.toml`."
  @spec load_schema!() :: schema()
  def load_schema! do
    case @schema_path |> File.read!() |> Toml.decode() do
      {:ok, schema} -> schema |> validate_schema!() |> attach_enum_reprs()
      {:error, reason} -> Mix.raise("Failed to parse #{@schema_path}: #{inspect(reason)}")
    end
  end

  # Annotate every `type = "enum"` field with the repr primitive of its enum so
  # the downstream sizing/decode helpers can read it as that primitive while the
  # Go type mapping still names the typed constant. Runs after validation so the
  # enum reference is known to resolve.
  @spec attach_enum_reprs(schema()) :: schema()
  defp attach_enum_reprs(schema) do
    emap = enums_map(schema)

    schema
    |> Map.update("structures", [], fn structs ->
      Enum.map(structs, &map_entry_fields(&1, emap))
    end)
    |> Map.update("sections", [], fn sections ->
      Enum.map(sections, &map_entry_fields(&1, emap))
    end)
    |> Map.update("command_fields", [], fn cfs -> Enum.map(cfs, &map_entry_fields(&1, emap)) end)
  end

  @spec map_entry_fields(map(), %{String.t() => enum()}) :: map()
  defp map_entry_fields(entry, emap) do
    entry
    |> maybe_map_fields("fields", emap)
    |> maybe_map_conditional_tail(emap)
  end

  @spec maybe_map_fields(map(), String.t(), %{String.t() => enum()}) :: map()
  defp maybe_map_fields(entry, key, emap) do
    case Map.get(entry, key) do
      fields when is_list(fields) ->
        Map.put(entry, key, Enum.map(fields, &annotate_enum_field(&1, emap)))

      _ ->
        entry
    end
  end

  @spec maybe_map_conditional_tail(map(), %{String.t() => enum()}) :: map()
  defp maybe_map_conditional_tail(entry, emap) do
    case Map.get(entry, "conditional_tail") do
      %{} = tail -> Map.put(entry, "conditional_tail", maybe_map_fields(tail, "fields", emap))
      _ -> entry
    end
  end

  @spec annotate_enum_field(map(), %{String.t() => enum()}) :: map()
  defp annotate_enum_field(%{"type" => "enum", "enum" => name} = field, emap) do
    Map.put(field, "repr", Map.fetch!(emap, name)["repr"])
  end

  defp annotate_enum_field(field, _emap), do: field

  @spec validate_schema!(schema()) :: schema()
  defp validate_schema!(schema) do
    validate_opcode_categories!(schema)
    validate_opcode_directions!(schema)
    validate_duplicate_values!(Map.fetch!(schema, "opcodes"), "opcode")
    validate_duplicate_values!(Map.fetch!(schema, "gui_actions"), "GUI action")
    validate_gui_action_canonicals!(Map.fetch!(schema, "gui_actions"))
    validate_framing!(schema)
    validate_consumers!(schema)
    validate_enums!(schema)
    validate_structures!(schema)
    validate_sections!(schema)
    validate_command_fields!(schema)
    validate_enum_field_refs!(schema)
    validate_conditional_tail_guards!(schema)
    schema
  end

  # A conditional_tail guard is decoded by substituting base-field names with
  # their decoded locals (go_guard_expression). It must render identically in Go
  # and Elixir after substitution, so the legal
  # grammar is the cross-language-common subset: base-field identifiers, integer
  # literals, the boolean literals `true`/`false`, comparison operators
  # (== != < > <= >=), and the connectives && / ||. Any other identifier (named
  # constant, helper call, a language keyword like Go's `in`) is emitted verbatim
  # and would not compile, so it is rejected here with a clear message instead.
  @guard_literals ~w(true false)

  @spec validate_conditional_tail_guards!(schema()) :: :ok
  defp validate_conditional_tail_guards!(schema) do
    entries =
      Map.get(schema, "structures", []) ++
        Map.get(schema, "sections", []) ++
        command_fields_list(schema)

    bad =
      entries
      |> Enum.filter(&entry_conditional_tail/1)
      |> Enum.flat_map(fn entry ->
        base = Map.get(entry, "fields", []) |> MapSet.new(& &1["name"])
        label = entry["name"] || entry["opcode"]

        (conditional_tail_guard(entry) || "")
        |> guard_identifiers()
        |> Enum.reject(&(MapSet.member?(base, &1) or &1 in @guard_literals))
        |> Enum.map(fn id -> "#{label} -> #{id}" end)
      end)

    case bad do
      [] ->
        :ok

      _ ->
        Mix.raise(
          "conditional_tail guards must reference only base fields in #{@schema_path}: " <>
            Enum.join(bad, ", ")
        )
    end
  end

  @spec guard_identifiers(String.t()) :: [String.t()]
  @spec guard_identifiers(String.t()) :: [String.t()]
  defp guard_identifiers(guard) do
    ~r/[A-Za-z_][A-Za-z0-9_]*/
    |> Regex.scan(guard)
    |> List.flatten()
  end

  @doc "Every artifact `run/1` writes, as `{path, content}`, rendered from a loaded `schema`."
  @spec generated_files(schema()) :: [generated_file()]
  def generated_files(schema) do
    Enum.map(renderers(), fn {path, render} -> {path, render.(schema)} end)
  end

  # The single table of output paths and their renderers; `generated_paths/0` projects it.
  @spec renderers() :: [{Path.t(), (schema() -> String.t())}]
  defp renderers do
    [
      {@generated_elixir_path, &elixir_file/1},
      {@generated_golden_fields_path, &golden_fields_elixir_file/1},
      {@generated_encode_path, &encode_elixir_file/1},
      {@generated_swift_path, &swift_file/1},
      {@generated_swift_enums_path, &swift_enums_file/1}
    ] ++
      Enum.map(Minga.Mix.ProtocolGenerator.Rust.paths(), fn path ->
        {path, &Minga.Mix.ProtocolGenerator.Rust.render(path, &1)}
      end)
  end

  @spec write_files!([generated_file()]) :: :ok
  defp write_files!(files) do
    Enum.each(files, fn {path, content} ->
      path |> Path.dirname() |> File.mkdir_p!()
      write_if_changed!(path, content)
    end)
  end

  @spec write_if_changed!(Path.t(), String.t()) :: :ok
  defp write_if_changed!(path, content) do
    case File.read(path) do
      {:ok, ^content} -> :ok
      _other -> File.write!(path, content)
    end
  end

  @spec check_files!([generated_file()]) :: :ok
  defp check_files!(files) do
    stale =
      Enum.filter(files, fn {path, expected} ->
        case File.read(path) do
          {:ok, actual} -> actual != expected
          {:error, _reason} -> true
        end
      end)

    case stale do
      [] -> :ok
      _ -> Mix.raise(outdated_message(stale))
    end
  end

  @spec outdated_message([generated_file()]) :: String.t()
  defp outdated_message(stale) do
    paths = Enum.map_join(stale, "\n", fn {path, _content} -> "  - #{path}" end)

    "Generated protocol artifacts are out of date. Run `mix protocol.gen` to regenerate build artifacts.\n#{paths}"
  end

  @spec elixir_file(schema()) :: String.t()
  defp elixir_file(schema) do
    opcodes = Map.fetch!(schema, "opcodes")
    actions = Map.fetch!(schema, "gui_actions")

    [
      "defmodule Minga.Protocol.Opcodes do\n",
      "  @moduledoc \"\"\"\n",
      "  Generated protocol opcode constants.\n\n",
      "  Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.\n",
      "  \"\"\"\n\n",
      "  # Protocol version\n",
      "  @spec protocol_version() :: non_neg_integer()\n",
      "  def protocol_version, do: #{protocol_version(schema)}\n\n",
      elixir_opcode_functions(opcodes),
      "\n",
      elixir_gui_action_functions(actions),
      "end\n"
    ]
    |> IO.iodata_to_binary()
  end

  @spec protocol_version(schema()) :: non_neg_integer()
  defp protocol_version(schema), do: Map.fetch!(schema, "protocol_version")

  @spec elixir_opcode_functions([opcode()]) :: iodata()
  defp elixir_opcode_functions(opcodes) do
    opcodes
    |> group_by_category()
    |> Enum.map(fn {category, entries} ->
      ["  # ", category_title(category), "\n", Enum.map(entries, &elixir_opcode_function/1), "\n"]
    end)
  end

  @spec elixir_opcode_function(opcode()) :: String.t()
  defp elixir_opcode_function(%{"name" => name, "value" => value}) do
    "  @spec #{name}() :: non_neg_integer()\n  def #{name}, do: #{hex(value)}\n"
  end

  @spec elixir_gui_action_functions([gui_action()]) :: iodata()
  defp elixir_gui_action_functions(actions) do
    [
      "  # GUI action sub-opcodes (Frontend to BEAM)\n",
      Enum.map(actions, fn %{"name" => name, "value" => value} ->
        "  @spec gui_action_#{name}() :: non_neg_integer()\n  def gui_action_#{name}, do: #{hex(value)}\n"
      end),
      "\n"
    ]
  end

  @spec swift_file(schema()) :: String.t()
  defp swift_file(schema) do
    opcodes = Map.fetch!(schema, "opcodes")
    actions = Map.fetch!(schema, "gui_actions")

    [
      "/// Generated protocol opcode constants.\n",
      "///\n",
      "/// Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.\n\n",
      "// MARK: - Protocol version\n\n",
      "public let PROTOCOL_VERSION: UInt16 = #{protocol_version(schema)}\n\n",
      swift_opcodes(opcodes),
      "// MARK: - GUI action sub-opcodes\n\n",
      Enum.map(actions, &swift_gui_action_line/1)
    ]
    |> IO.iodata_to_binary()
  end

  @spec swift_opcodes([opcode()]) :: iodata()
  defp swift_opcodes(opcodes) do
    opcodes
    |> group_by_category()
    |> Enum.map(fn {category, entries} ->
      [
        "// MARK: - ",
        category_title(category),
        "\n\n",
        Enum.map(entries, &swift_opcode_line/1),
        "\n"
      ]
    end)
  end

  @spec swift_opcode_line(opcode()) :: String.t()
  defp swift_opcode_line(%{"name" => name, "value" => value}) do
    "public let OP_#{constant_name(name)}: UInt8 = #{hex(value)}\n"
  end

  @spec swift_gui_action_line(gui_action()) :: String.t()
  defp swift_gui_action_line(%{"name" => name, "value" => value}) do
    "public let GUI_ACTION_#{constant_name(name)}: UInt8 = #{hex(value)}\n"
  end

  @spec validate_opcode_categories!(schema()) :: :ok
  defp validate_opcode_categories!(schema) do
    invalid =
      schema
      |> Map.fetch!("opcodes")
      |> Enum.reject(fn entry -> Map.get(entry, "category") in @allowed_opcode_categories end)
      |> Enum.map_join(", ", fn entry -> "#{entry["name"]}(#{entry["category"]})" end)

    case invalid do
      "" -> :ok
      _ -> Mix.raise("Invalid opcode categories in #{@schema_path}: #{invalid}")
    end
  end

  @spec validate_opcode_directions!(schema()) :: :ok
  defp validate_opcode_directions!(schema) do
    invalid =
      schema
      |> Map.fetch!("opcodes")
      |> Enum.reject(fn entry -> Map.get(entry, "direction") in @allowed_opcode_directions end)
      |> Enum.map_join(", ", fn entry -> "#{entry["name"]}(#{entry["direction"]})" end)

    case invalid do
      "" -> :ok
      _ -> Mix.raise("Invalid opcode directions in #{@schema_path}: #{invalid}")
    end
  end

  @spec validate_duplicate_values!([opcode() | gui_action()], String.t()) :: :ok
  defp validate_duplicate_values!(entries, label) do
    duplicates =
      entries
      |> Enum.group_by(& &1["value"])
      |> Enum.filter(fn {_value, grouped} -> Enum.count(grouped) > 1 end)
      |> Enum.map_join(", ", fn {value, grouped} ->
        names = Enum.map_join(grouped, ", ", & &1["name"])
        "#{hex(value)}: #{names}"
      end)

    case duplicates do
      "" -> :ok
      _ -> Mix.raise("Duplicate #{label} values in #{@schema_path}: #{duplicates}")
    end
  end

  @spec validate_gui_action_canonicals!([gui_action()]) :: :ok
  defp validate_gui_action_canonicals!(actions) do
    action_names = MapSet.new(Enum.map(actions, & &1["name"]))

    invalid =
      actions
      |> Enum.flat_map(&invalid_canonical_reference(&1, action_names))
      |> Enum.join(", ")

    case invalid do
      "" -> :ok
      _ -> Mix.raise("Invalid gui_action canonical references in #{@schema_path}: #{invalid}")
    end
  end

  @spec invalid_canonical_reference(gui_action(), MapSet.t(String.t())) :: [String.t()]
  defp invalid_canonical_reference(%{"canonical" => nil}, _action_names), do: []

  defp invalid_canonical_reference(%{"canonical" => canonical, "name" => name}, action_names)
       when is_binary(canonical) do
    canonical_result(MapSet.member?(action_names, canonical), name, canonical)
  end

  defp invalid_canonical_reference(_action, _action_names), do: []

  @spec canonical_result(boolean(), String.t(), String.t()) :: [String.t()]
  defp canonical_result(true, _name, _canonical), do: []
  defp canonical_result(false, name, canonical), do: ["#{name} -> #{canonical}"]

  @spec group_by_category([opcode()]) :: [{String.t(), [opcode()]}]
  defp group_by_category(opcodes) do
    {groups, order} =
      Enum.reduce(opcodes, {%{}, []}, fn %{"category" => category} = opcode, {groups, order} ->
        order = add_category_order(order, category)
        groups = Map.update(groups, category, [opcode], &[opcode | &1])
        {groups, order}
      end)

    Enum.map(order, fn category ->
      {category, groups |> Map.fetch!(category) |> Enum.reverse()}
    end)
  end

  @spec add_category_order([String.t()], String.t()) :: [String.t()]
  defp add_category_order(order, category) do
    if category in order do
      order
    else
      List.insert_at(order, -1, category)
    end
  end

  @spec category_title(String.t()) :: String.t()
  defp category_title(category) do
    category
    |> String.replace("_", " ")
    |> String.split(" ")
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  # ── Framing (command_size) ────────────────────────────────────────────────
  #
  # Every `beam_to_frontend` opcode declares a `framing` describing how a
  # frontend computes the on-wire byte length of one command so it can advance
  # through a batch. Kinds:
  #
  #   fixed:N    exactly N bytes
  #   len16      opcode(1) + payload_len(u16) + payload   => 3 + len
  #   len32      opcode(1) + payload_len(u32) + payload   => 5 + len
  #   sectioned  opcode(1) + section_count(u8) + sections => 2 + sum(3 + section_len)
  #   sectioned32 opcode(1) + section_count(u8) + sections => 2 + sum(5 + section_len)
  #   custom     bespoke layout; the frontend's decoder owns sizing
  #
  # The framing is the schema's statement of each command's layout; the decoders
  # in `rust/minga-wire` and the Go TUI follow it. This generator emits no command
  # sizer of its own.

  @allowed_simple_framings ~w(len16 len32 sectioned sectioned32 custom)

  # Every frontend that receives beam_to_frontend opcodes. `swift` names the macOS
  # app, whose traffic the shared Rust core decodes on its behalf.
  # Each opcode names each one exactly once, in `consumers` or in `skip`.
  @frontends ["swift", "go", "rust"]

  @doc "Validates each frontend's required or intentionally skipped opcode contract."
  @spec validate_consumers!(schema()) :: :ok
  def validate_consumers!(schema) do
    Enum.each(framing_opcodes(schema), fn opcode ->
      consumers = Map.get(opcode, "consumers", [])
      skips = Map.get(opcode, "skip", %{})

      valid? =
        is_list(consumers) and is_map(skips) and
          Enum.all?(consumers, &(&1 in @frontends)) and
          Enum.all?(skips, fn {frontend, reason} ->
            frontend in @frontends and is_binary(reason) and
              String.trim(reason) != "" and not String.contains?(reason, ["\n", "\r"])
          end) and
          Enum.sort(consumers ++ Map.keys(skips)) == Enum.sort(@frontends)

      unless valid? do
        Mix.raise(
          "Invalid consumers/skip for beam_to_frontend opcode #{opcode["name"]}: " <>
            "declare swift, go and rust exactly once, as consumers or skips with one-line reasons"
        )
      end
    end)
  end

  @spec validate_framing!(schema()) :: :ok
  defp validate_framing!(schema) do
    invalid =
      schema
      |> Map.fetch!("opcodes")
      |> Enum.filter(&(Map.get(&1, "direction") == "beam_to_frontend"))
      |> Enum.reject(&valid_framing?(Map.get(&1, "framing")))
      |> Enum.map_join(", ", fn entry -> "#{entry["name"]}(#{inspect(entry["framing"])})" end)

    case invalid do
      "" ->
        :ok

      _ ->
        Mix.raise(
          "Missing/invalid framing for beam_to_frontend opcodes in #{@schema_path}: #{invalid}"
        )
    end
  end

  @spec valid_framing?(term()) :: boolean()
  defp valid_framing?(framing) when framing in @allowed_simple_framings, do: true
  defp valid_framing?("fixed:" <> rest), do: match?({_int, ""}, Integer.parse(rest))
  defp valid_framing?(_framing), do: false

  # ── Enums ─────────────────────────────────────────────────────────────────
  #
  # An [[enums]] entry declares a closed byte vocabulary. A field references it
  # with `type = "enum", enum = "<name>"`; it is sized and decoded as the
  # underlying `repr` primitive and surfaces in generated decoders as a typed
  # constant. Validation guards the invariants the consult locked: unique value
  # bytes, every byte in range for the repr, and a `default` that resolves to a
  # declared value.

  @type enum :: %{String.t() => term()}

  @enum_repr_max %{"u8" => 0xFF, "u16" => 0xFFFF, "u32" => 0xFFFFFFFF}

  @spec enums_list(schema()) :: [enum()]
  defp enums_list(schema), do: Map.get(schema, "enums", [])

  @spec enums_map(schema()) :: %{String.t() => enum()}
  defp enums_map(schema), do: Map.new(enums_list(schema), fn e -> {e["name"], e} end)

  @spec enum_field?(map()) :: boolean()
  defp enum_field?(%{"type" => "enum"}), do: true
  defp enum_field?(_field), do: false

  @spec validate_enums!(schema()) :: :ok
  defp validate_enums!(schema) do
    enums = enums_list(schema)
    validate_enum_names!(enums)

    Enum.each(enums, fn enum ->
      validate_enum_repr!(enum)
      validate_enum_values!(enum)
      validate_enum_default!(enum)
    end)
  end

  @spec validate_enum_names!([enum()]) :: :ok
  defp validate_enum_names!(enums) do
    names = Enum.map(enums, & &1["name"])
    dupes = names -- Enum.uniq(names)

    case dupes do
      [] ->
        :ok

      _ ->
        Mix.raise("Duplicate enum names in #{@schema_path}: #{Enum.join(Enum.uniq(dupes), ", ")}")
    end
  end

  @spec validate_enum_repr!(enum()) :: :ok
  defp validate_enum_repr!(%{"repr" => repr})
       when is_map_key(@enum_repr_max, repr),
       do: :ok

  defp validate_enum_repr!(%{"name" => name} = enum) do
    Mix.raise(
      "Enum #{name} has invalid repr #{inspect(enum["repr"])} in #{@schema_path} (allowed: u8, u16, u32)"
    )
  end

  @spec validate_enum_values!(enum()) :: :ok
  defp validate_enum_values!(%{"name" => name, "repr" => repr} = enum) do
    values = Map.get(enum, "values", [])
    max = @enum_repr_max[repr]

    out_of_range =
      values
      |> Enum.reject(fn v -> is_integer(v["value"]) and v["value"] >= 0 and v["value"] <= max end)
      |> Enum.map_join(", ", fn v -> "#{v["name"]}=#{inspect(v["value"])}" end)

    case out_of_range do
      "" ->
        :ok

      _ ->
        Mix.raise(
          "Enum #{name} values out of range for #{repr} in #{@schema_path}: #{out_of_range}"
        )
    end

    byte_values = Enum.map(values, & &1["value"])
    dupes = byte_values -- Enum.uniq(byte_values)

    case dupes do
      [] ->
        :ok

      _ ->
        Mix.raise(
          "Enum #{name} has duplicate value bytes in #{@schema_path}: #{Enum.join(Enum.uniq(dupes), ", ")}"
        )
    end
  end

  @spec validate_enum_default!(enum()) :: :ok
  defp validate_enum_default!(%{"default" => nil}), do: :ok
  defp validate_enum_default!(enum) when not is_map_key(enum, "default"), do: :ok

  defp validate_enum_default!(%{"name" => name, "default" => default} = enum) do
    value_names = enum |> Map.get("values", []) |> MapSet.new(& &1["name"])

    if MapSet.member?(value_names, default) do
      :ok
    else
      Mix.raise(
        "Enum #{name} default #{inspect(default)} is not a declared value in #{@schema_path}"
      )
    end
  end

  @spec validate_enum_field_refs!(schema()) :: :ok
  defp validate_enum_field_refs!(schema) do
    emap = enums_map(schema)

    entries =
      Map.get(schema, "structures", []) ++
        Enum.reject(sections_list(schema), &entry_custom_layout?/1) ++
        command_fields_list(schema)

    bad =
      entries
      |> Enum.flat_map(fn entry ->
        label = entry["name"] || entry["opcode"]
        Enum.map(entry_fields(entry), &{label, &1})
      end)
      |> Enum.filter(fn {_label, field} ->
        enum_field?(field) and not Map.has_key?(emap, field["enum"])
      end)
      |> Enum.map_join(", ", fn {label, field} ->
        "#{label}.#{field["name"]} -> #{inspect(field["enum"])}"
      end)

    case bad do
      "" -> :ok
      _ -> Mix.raise("Fields reference unknown enums in #{@schema_path}: #{bad}")
    end
  end

  @spec framing_opcodes(schema()) :: [opcode()]
  defp framing_opcodes(schema) do
    schema
    |> Map.fetch!("opcodes")
    |> Enum.filter(&(Map.get(&1, "direction") == "beam_to_frontend"))
    |> Enum.sort_by(& &1["value"])
  end

  # ── Structures & Sections: validation ──────────────────────────────────

  @type structure :: %{String.t() => term()}
  @type section :: %{String.t() => term()}

  @spec structures_map(schema()) :: %{String.t() => structure()}
  defp structures_map(schema) do
    schema
    |> Map.get("structures", [])
    |> Map.new(fn s -> {s["name"], s} end)
  end

  @spec sections_list(schema()) :: [section()]
  defp sections_list(schema), do: Map.get(schema, "sections", [])

  @spec entry_fields(map()) :: [map()]
  defp entry_fields(entry) do
    fields = Map.get(entry, "fields", [])

    case Map.get(entry, "conditional_tail") do
      %{"fields" => tail_fields} -> fields ++ tail_fields
      _ -> fields
    end
  end

  @spec entry_conditional_tail(map()) :: map() | nil
  defp entry_conditional_tail(entry), do: Map.get(entry, "conditional_tail")

  @spec entry_custom_layout?(map()) :: boolean()
  defp entry_custom_layout?(entry), do: Map.get(entry, "layout") == "custom"

  @spec conditional_tail_fields(map()) :: [map()]
  defp conditional_tail_fields(entry) do
    case entry_conditional_tail(entry) do
      %{"fields" => fields} -> fields
      _ -> []
    end
  end

  @spec conditional_tail_guard(map()) :: String.t() | nil
  defp conditional_tail_guard(entry) do
    case entry_conditional_tail(entry) do
      %{"guard" => guard} when is_binary(guard) -> guard
      _ -> nil
    end
  end

  @type command_fields :: %{String.t() => term()}

  @spec command_fields_list(schema()) :: [command_fields()]
  defp command_fields_list(schema), do: Map.get(schema, "command_fields", [])

  @spec validate_structures!(schema()) :: :ok
  defp validate_structures!(schema) do
    structures = Map.get(schema, "structures", [])
    names = Enum.map(structures, & &1["name"])
    dupes = names -- Enum.uniq(names)

    case dupes do
      [] ->
        :ok

      _ ->
        Mix.raise(
          "Duplicate structure names in #{@schema_path}: #{Enum.join(Enum.uniq(dupes), ", ")}"
        )
    end

    smap = Map.new(structures, fn s -> {s["name"], s} end)
    validate_struct_references!(structures, smap)
  end

  @spec validate_struct_references!([structure()], %{String.t() => structure()}) :: :ok
  defp validate_struct_references!(structures, smap) do
    bad =
      structures
      |> Enum.flat_map(fn s -> Enum.map(entry_fields(s), &{s["name"], &1}) end)
      |> Enum.filter(fn {_parent, field} ->
        (field["type"] == "struct" or field["type"] == "counted_array") and
          is_binary(field["element"]) and
          not element_resolves?(field["type"], field["element"], smap)
      end)
      |> Enum.map_join(", ", fn {parent, field} ->
        "#{parent}.#{field["name"]} -> #{field["element"]}"
      end)

    case bad do
      "" -> :ok
      _ -> Mix.raise("Unresolved struct references in #{@schema_path}: #{bad}")
    end
  end

  @doc "Validates section definitions in a decoded protocol schema."
  @spec validate_sections!(schema()) :: :ok
  def validate_sections!(schema) do
    sections = sections_list(schema)
    opcode_names = schema |> Map.fetch!("opcodes") |> MapSet.new(& &1["name"])
    smap = structures_map(schema)

    validate_section_opcodes!(sections, opcode_names)
    validate_section_ids!(sections)
    validate_section_element_refs!(sections, smap)
    validate_section_field_refs!(sections, smap)
    validate_repeatable_sections!(sections)
    validate_optional_fields!(schema, sections)
  end

  @spec validate_repeatable_sections!([section()]) :: :ok
  defp validate_repeatable_sections!(sections) do
    non_bool =
      sections
      |> Enum.filter(&(Map.has_key?(&1, "repeatable") and not is_boolean(&1["repeatable"])))
      |> Enum.map(fn s -> "#{s["opcode"]}/#{s["name"]}" end)

    raise_if_any!(non_bool, "`repeatable` must be a boolean")

    non_counted =
      sections
      |> Enum.filter(
        &(Map.get(&1, "repeatable", false) == true and s_layout(&1) != "counted_array")
      )
      |> Enum.map(fn s -> "#{s["opcode"]}/#{s["name"]}" end)

    raise_if_any!(non_counted, "`repeatable = true` is only allowed on counted_array sections")
  end

  @spec s_layout(section()) :: String.t() | nil
  defp s_layout(section), do: Map.get(section, "layout")

  # `optional = true` is a section-only, suffix-only tail marker. It is rejected
  # on command_fields, structures, and counted_array-layout sections (none carry
  # a section window), and within an inline section the optional fields must form
  # a contiguous trailing run (a non-optional field may not follow an optional
  # one). Conditional-tail fields are never optional: a guarded tail is all-or-
  # nothing, decoded only when its guard holds.
  @spec validate_optional_fields!(schema(), [section()]) :: :ok
  defp validate_optional_fields!(schema, sections) do
    raise_if_any!(
      non_section_optionals(schema),
      "`optional = true` is only allowed on section fields"
    )

    raise_if_any!(
      counted_array_optionals(sections),
      "`optional = true` is not allowed on counted_array sections"
    )

    raise_if_any!(
      conditional_tail_optionals(sections),
      "`optional = true` is not allowed on conditional_tail fields"
    )

    raise_if_any!(
      non_suffix_optional_sections(sections),
      "`optional = true` fields must be a contiguous trailing suffix"
    )
  end

  @spec raise_if_any!([String.t()], String.t()) :: :ok
  defp raise_if_any!([], _message), do: :ok

  defp raise_if_any!(bad, message),
    do: Mix.raise("#{message} in #{@schema_path}: #{Enum.join(bad, ", ")}")

  @spec non_section_optionals(schema()) :: [String.t()]
  defp non_section_optionals(schema) do
    (Map.get(schema, "structures", []) ++ command_fields_list(schema))
    |> Enum.flat_map(fn entry ->
      entry
      |> entry_fields()
      |> Enum.filter(&field_optional?/1)
      |> Enum.map(fn field -> "#{entry["name"] || entry["opcode"]}.#{field["name"]}" end)
    end)
  end

  @spec counted_array_optionals([section()]) :: [String.t()]
  defp counted_array_optionals(sections) do
    sections
    |> Enum.filter(fn s -> s["layout"] == "counted_array" end)
    |> Enum.flat_map(&optional_field_labels/1)
  end

  @spec conditional_tail_optionals([section()]) :: [String.t()]
  defp conditional_tail_optionals(sections) do
    Enum.flat_map(sections, fn s ->
      s
      |> conditional_tail_fields()
      |> Enum.filter(&field_optional?/1)
      |> Enum.map(fn f -> "#{s["opcode"]}/#{s["name"]}.#{f["name"]}" end)
    end)
  end

  @spec non_suffix_optional_sections([section()]) :: [String.t()]
  defp non_suffix_optional_sections(sections) do
    sections
    |> Enum.reject(fn s ->
      entry_custom_layout?(s) or s["layout"] == "counted_array" or
        s |> Map.get("fields", []) |> optional_suffix?()
    end)
    |> Enum.map(fn s -> "#{s["opcode"]}/#{s["name"]}" end)
  end

  @spec optional_field_labels(section()) :: [String.t()]
  defp optional_field_labels(s) do
    s
    |> entry_fields()
    |> Enum.filter(&field_optional?/1)
    |> Enum.map(fn field -> "#{s["opcode"]}/#{s["name"]}.#{field["name"]}" end)
  end

  # True when no required (non-optional) field follows an optional one.
  @spec optional_suffix?([map()]) :: boolean()
  defp optional_suffix?(fields) do
    fields
    |> Enum.drop_while(&(not field_optional?(&1)))
    |> Enum.all?(&field_optional?/1)
  end

  @spec field_optional?(map()) :: boolean()
  defp field_optional?(field), do: Map.get(field, "optional", false) == true

  @spec validate_section_opcodes!([section()], MapSet.t()) :: :ok
  defp validate_section_opcodes!(sections, opcode_names) do
    bad =
      sections
      |> Enum.reject(&MapSet.member?(opcode_names, &1["opcode"]))
      |> Enum.map_join(", ", fn s -> "#{s["opcode"]}/#{s["name"]}" end)

    case bad do
      "" -> :ok
      _ -> Mix.raise("Sections reference unknown opcodes in #{@schema_path}: #{bad}")
    end
  end

  @spec validate_section_ids!([section()]) :: :ok
  defp validate_section_ids!(sections) do
    bad =
      sections
      |> Enum.group_by(& &1["opcode"])
      |> Enum.flat_map(fn {opcode, secs} ->
        secs
        |> Enum.group_by(& &1["id"])
        |> Enum.filter(fn {_id, grouped} -> Enum.count(grouped) > 1 end)
        |> Enum.map(fn {id, _grouped} -> "#{opcode}:#{hex(id)}" end)
      end)
      |> Enum.join(", ")

    case bad do
      "" -> :ok
      _ -> Mix.raise("Duplicate section IDs in #{@schema_path}: #{bad}")
    end
  end

  @spec validate_section_element_refs!([section()], %{String.t() => structure()}) :: :ok
  defp validate_section_element_refs!(sections, smap) do
    bad =
      sections
      |> Enum.filter(fn s -> s["layout"] == "counted_array" and is_binary(s["element"]) end)
      |> Enum.reject(fn s -> element_resolves?("counted_array", s["element"], smap) end)
      |> Enum.map_join(", ", fn s -> "#{s["opcode"]}/#{s["name"]} -> #{s["element"]}" end)

    case bad do
      "" -> :ok
      _ -> Mix.raise("Sections reference unknown structures in #{@schema_path}: #{bad}")
    end
  end

  @spec validate_section_field_refs!([section()], %{String.t() => structure()}) :: :ok
  defp validate_section_field_refs!(sections, smap) do
    bad =
      sections
      |> Enum.reject(&entry_custom_layout?/1)
      |> Enum.flat_map(fn s -> Enum.map(entry_fields(s), &{s, &1}) end)
      |> Enum.filter(fn {_s, field} ->
        (field["type"] == "struct" or field["type"] == "counted_array") and
          is_binary(field["element"]) and
          not element_resolves?(field["type"], field["element"], smap)
      end)
      |> Enum.map_join(", ", fn {s, field} ->
        "#{s["opcode"]}/#{s["name"]}.#{field["name"]} -> #{field["element"]}"
      end)

    case bad do
      "" -> :ok
      _ -> Mix.raise("Section fields reference unknown structures in #{@schema_path}: #{bad}")
    end
  end

  @spec validate_command_fields!(schema()) :: :ok
  defp validate_command_fields!(schema) do
    command_fields = command_fields_list(schema)
    opcode_names = schema |> Map.fetch!("opcodes") |> MapSet.new(& &1["name"])
    smap = structures_map(schema)

    # All command_fields opcodes must reference existing opcodes
    bad_opcodes =
      command_fields
      |> Enum.reject(&MapSet.member?(opcode_names, &1["opcode"]))
      |> Enum.map_join(", ", & &1["opcode"])

    case bad_opcodes do
      "" ->
        :ok

      _ ->
        Mix.raise("command_fields reference unknown opcodes in #{@schema_path}: #{bad_opcodes}")
    end

    # Validate struct/counted_array field references (base fields + conditional tail)
    bad_refs =
      command_fields
      |> Enum.flat_map(fn cf -> Enum.map(entry_fields(cf), &{cf, &1}) end)
      |> Enum.filter(fn {_cf, field} ->
        (field["type"] == "struct" or field["type"] == "counted_array") and
          is_binary(field["element"]) and
          not element_resolves?(field["type"], field["element"], smap)
      end)
      |> Enum.map_join(", ", fn {cf, field} ->
        "#{cf["opcode"]}.#{field["name"]} -> #{field["element"]}"
      end)

    case bad_refs do
      "" ->
        :ok

      _ ->
        Mix.raise("command_fields reference unknown structures in #{@schema_path}: #{bad_refs}")
    end
  end

  # ── Type model helpers ───────────────────────────────────────────────────

  @primitive_sizes %{
    "u8" => 1,
    "u16" => 2,
    "u24" => 3,
    "u32" => 4,
    "u64" => 8,
    "rgb" => 3
  }

  @spec translate_guard(String.t(), [{String.t(), String.t()}]) :: String.t()
  defp translate_guard(guard, replacements) do
    Enum.reduce(replacements, guard, fn {from, to}, acc ->
      Regex.replace(~r/\b#{Regex.escape(from)}\b/, acc, to)
    end)
  end

  # A counted_array element is either a named structure or a bare wire type
  # (primitive or string), which lets counted_array hold primitives directly
  # without a single-field wrapper structure.
  @element_wire_types ~w(u8 u16 u24 u32 u64 rgb string8 string16 string32)
  # Whether a struct/counted_array element reference resolves: counted_array may
  # name a bare wire type (primitive/string) or a structure; a struct field must
  # name a defined structure.
  @spec element_resolves?(String.t(), term(), %{String.t() => structure()}) :: boolean()
  defp element_resolves?("counted_array", element, smap),
    do: element in @element_wire_types or Map.has_key?(smap, element)

  defp element_resolves?(_type, element, smap), do: Map.has_key?(smap, element)

  @spec go_struct_name(String.t()) :: String.t()
  defp go_struct_name(name) do
    name
    |> String.split("_")
    |> Enum.map_join("", &String.capitalize/1)
  end

  # Golden manifest convention: common acronyms are fully uppercased (ID, FG, BG, URL, etc.)
  @go_acronyms %{
    "id" => "ID",
    "fg" => "FG",
    "bg" => "BG",
    "url" => "URL",
    "ip" => "IP",
    "lsp" => "LSP"
  }

  @spec go_field_name(String.t()) :: String.t()
  defp go_field_name(name) do
    name
    |> String.split("_")
    |> Enum.map_join("", fn part ->
      Map.get(@go_acronyms, part, String.capitalize(part))
    end)
  end

  # ── Elixir: golden_fields.ex (golden fixture field metadata) ─────────────
  #
  # Emits a schema-derived description of every golden unit's field layout so the
  # Elixir golden-fixture builder can construct expected maps keyed by the exact
  # Go struct field names the generated decoders produce, without hand-mapping
  # snake_case to Go's PascalCase. Each field entry is
  # `{schema_name, go_name, shape}` where shape is one of:
  #   :scalar | :string
  #   {:struct, [field_entry]}            (nested fixed/section struct)
  #   {:array, element_shape}             (counted_array; element_shape is
  #                                        :scalar | :string | {:struct, [...]})
  # Counted-array elements that are bare wire types use :scalar/:string; struct
  # elements expand recursively. This is metadata only; the generated Go decoder
  # and the expected JSON are the two sides the golden test compares.

  @spec golden_fields_elixir_file(schema()) :: String.t()
  defp golden_fields_elixir_file(schema) do
    smap = structures_map(schema)
    units = golden_field_units(schema, smap)

    [
      "defmodule Minga.Protocol.GoldenFields do\n",
      "  @moduledoc \"\"\"\n",
      "  Generated golden-fixture field metadata.\n\n",
      "  Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.\n",
      "  \"\"\"\n\n",
      "  @units %{\n",
      Enum.map_join(units, "", fn {name, fields} ->
        "    #{inspect(name)} => #{golden_fields_inspect(fields)},\n"
      end),
      "  }\n\n",
      "  @doc \"Ordered `{schema_name, go_name, shape}` field list for a golden decoder unit.\"\n",
      "  @spec fields(String.t()) :: [tuple()] | nil\n",
      "  def fields(unit), do: Map.get(@units, unit)\n\n",
      "  @doc \"All golden decoder unit names.\"\n",
      "  @spec units() :: [String.t()]\n",
      "  def units, do: Map.keys(@units)\n",
      "end\n"
    ]
    |> IO.iodata_to_binary()
  end

  @spec golden_field_units(schema(), %{String.t() => structure()}) :: [{String.t(), [tuple()]}]
  defp golden_field_units(schema, smap) do
    section_units =
      schema
      |> sections_list()
      |> Enum.reject(&entry_custom_layout?/1)
      |> Enum.map(fn s ->
        name = "#{go_struct_name(s["opcode"])}#{go_struct_name(s["name"])}"
        {name, golden_unit_fields(s, smap)}
      end)

    command_field_units =
      schema
      |> command_fields_list()
      |> Enum.map(fn cf ->
        name = go_struct_name(cf["opcode"]) <> "Fields"
        {name, golden_unit_fields(cf, smap)}
      end)

    Enum.sort_by(section_units ++ command_field_units, fn {name, _} -> name end)
  end

  # A counted_array section (e.g. gui_picker.items) decodes to a bare slice, so
  # its "fields" are the single element's shape under the schema name "items".
  @spec golden_unit_fields(map(), %{String.t() => structure()}) :: [tuple()]
  defp golden_unit_fields(%{"layout" => "counted_array", "element" => element} = entry, smap) do
    [{entry["name"], go_field_name(entry["name"]), {:array, golden_element_shape(element, smap)}}]
  end

  defp golden_unit_fields(entry, smap) do
    Enum.map(entry_fields(entry), &golden_field_entry(&1, smap))
  end

  @spec golden_field_entry(map(), %{String.t() => structure()}) :: tuple()
  defp golden_field_entry(%{"name" => name} = field, smap) do
    {name, go_field_name(name), golden_field_shape(field, smap)}
  end

  @spec golden_field_shape(map(), %{String.t() => structure()}) :: term()
  defp golden_field_shape(%{"type" => type}, _smap)
       when type in ["string8", "string16", "string32"],
       do: :string

  defp golden_field_shape(%{"type" => "struct", "element" => element}, smap) do
    {:struct, golden_struct_fields(element, smap)}
  end

  defp golden_field_shape(%{"type" => "counted_array", "element" => element}, smap) do
    {:array, golden_element_shape(element, smap)}
  end

  defp golden_field_shape(_field, _smap), do: :scalar

  @spec golden_element_shape(String.t(), %{String.t() => structure()}) :: term()
  defp golden_element_shape(element, _smap) when element in ["string8", "string16", "string32"],
    do: :string

  defp golden_element_shape(element, _smap) when element in @element_wire_types, do: :scalar

  defp golden_element_shape(element, smap), do: {:struct, golden_struct_fields(element, smap)}

  @spec golden_struct_fields(String.t(), %{String.t() => structure()}) :: [tuple()]
  defp golden_struct_fields(element, smap) do
    case Map.get(smap, element) do
      nil -> []
      structure -> Enum.map(entry_fields(structure), &golden_field_entry(&1, smap))
    end
  end

  @spec golden_fields_inspect([tuple()]) :: String.t()
  defp golden_fields_inspect(fields), do: inspect(fields, limit: :infinity)

  # ── Swift: ProtocolEnums.generated.swift ─────────────────────────────────
  #
  # The macOS app decodes no protocol traffic: the shared Rust core (`rust/minga-macos-core`)
  # frames, decodes and commits every packet, so the schema emits no Swift decoder,
  # decoded record type or command size table. The app still names a few schema
  # vocabularies by value (a frame rejection's reason and disposition, an approval
  # decision it encodes), so each schema enum becomes a Swift `enum Name: <repr>`
  # under the caseless `GeneratedProtocol` namespace, with the raw value the wire
  # carries and nothing else.

  @swift_enum_repr_types %{
    "u8" => "UInt8",
    "u16" => "UInt16",
    "u32" => "UInt32"
  }

  @spec swift_enums_file(schema()) :: String.t()
  defp swift_enums_file(schema) do
    [
      "// Generated protocol enum vocabularies.\n",
      "//\n",
      "// Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.\n\n",
      "/// Namespace for the schema's enum vocabularies, by the raw values the wire carries.\n",
      "public enum GeneratedProtocol {\n",
      enums_list(schema)
      |> Enum.map(&swift_enum_definition/1)
      |> Enum.intersperse("\n"),
      "}\n"
    ]
    |> IO.iodata_to_binary()
  end

  @spec swift_enum_definition(enum()) :: iodata()
  defp swift_enum_definition(enum) do
    repr = Map.fetch!(@swift_enum_repr_types, enum["repr"])

    [
      "    public enum #{swift_struct_name(enum["name"])}: #{repr}, Equatable, Sendable {\n",
      Enum.map(Map.get(enum, "values", []), fn v ->
        "        case #{swift_enum_case_name(v["name"])} = #{v["value"]}\n"
      end),
      "    }\n"
    ]
  end

  @spec swift_struct_name(String.t()) :: String.t()
  defp swift_struct_name(name) do
    name
    |> String.split("_")
    |> Enum.map_join("", &String.capitalize/1)
  end

  # Swift convention: lowerCamelCase fields. Acronyms stay uppercase only when the
  # whole word is the acronym; mirrors the Go acronym set so field intent reads the
  # same across languages.
  # Swift's reserved words, which cannot name a field, local or case without backticks.
  @swift_keywords ~w(associatedtype class deinit enum extension fileprivate func import init inout internal let open operator private precedencegroup protocol public rethrows static struct subscript typealias var break case catch continue default defer do else fallthrough for guard if in repeat return throw switch where while as false is nil self Self super throws true try)
  @swift_acronyms %{
    "id" => "ID",
    "fg" => "FG",
    "bg" => "BG",
    "url" => "URL",
    "ip" => "IP",
    "lsp" => "LSP"
  }

  @spec swift_lower_camel(String.t()) :: String.t()
  defp swift_lower_camel(name) do
    case String.split(name, "_") do
      [first | rest] ->
        first <>
          Enum.map_join(rest, "", fn part ->
            Map.get(@swift_acronyms, part, String.capitalize(part))
          end)

      _ ->
        name
    end
  end

  # An enum case name. Swift keywords (struct, enum, default, …) are legal case
  # names only when escaped with backticks, so they are quoted here and at every
  # `.case` reference site.
  @spec swift_enum_case_name(String.t()) :: String.t()
  defp swift_enum_case_name(name) do
    camel = swift_lower_camel(name)
    if camel in @swift_keywords, do: "`#{camel}`", else: camel
  end

  # ── Elixir: encode.ex (pure schema-derived encoders) ─────────────────────
  #
  # Emits one pure `encode_<unit>(model) :: iodata()` per wire record (structure,
  # non-custom section, command_fields) plus one `encode_<enum>(atom) :: byte`
  # clause set per enum. Each encoder is the structural inverse of the generated
  # Go decoder above: fixed primitives become big-endian bitstrings, strings a
  # length prefix + bytes, structs delegate to the element's encoder, counted
  # arrays a count prefix + mapped elements, conditional tails a guard on base
  # fields that emits the tail iodata or `[]`, and enum fields an atom -> byte
  # mapping with the schema `default` byte as the fallback (the inverse of the Go
  # byte -> typed constant mapping).
  #
  # The encoders are pure serialization only: no caching, no derivation, no
  # nil-handling. The adapter layer keeps the fingerprint/skip-if-unchanged shell
  # and the Layer 2 builders normalize the model (defaulting, derivation, clamps)
  # before calling these. Field values are read by schema name from the model
  # struct or map, matching the names the hand-written encoders consume today.

  @doc false
  @spec render_encode_module(schema(), module()) :: String.t()
  def render_encode_module(schema, module_name) when is_atom(module_name) do
    schema
    |> attach_enum_reprs()
    |> encode_elixir_file(module_name)
  end

  @spec encode_elixir_file(schema()) :: String.t()
  defp encode_elixir_file(schema), do: encode_elixir_file(schema, Minga.Protocol.Encode)

  @spec encode_elixir_file(schema(), module()) :: String.t()
  defp encode_elixir_file(schema, module_name) do
    smap = structures_map(schema)
    enums = enums_list(schema)
    structures = Map.get(schema, "structures", [])
    sections = sections_list(schema) |> Enum.reject(&entry_custom_layout?/1)
    command_fields = command_fields_list(schema)

    [
      "defmodule #{inspect(module_name)} do\n",
      "  @moduledoc \"\"\"\n",
      "  Generated pure protocol encoders.\n\n",
      "  Generated from `docs/protocol_schema.toml` by `mix protocol.gen`. Do not edit by hand.\n\n",
      "  Each `encode_*/1` validates schema-owned bounded fields immediately before\n",
      "  emitting them and returns the on-wire iodata for one schema record.\n",
      "  \"\"\"\n\n",
      "  alias Minga.Protocol.EncodingError\n\n",
      Enum.map(enums, &elixir_encode_enum/1),
      Enum.map(structures, fn entry ->
        elixir_record_encoder(
          encode_fn_name(entry["name"]),
          String.to_atom(entry["name"]),
          entry,
          smap
        )
      end),
      Enum.map(sections, fn entry ->
        elixir_record_encoder(
          section_encode_fn_name(entry),
          String.to_atom(entry["opcode"]),
          entry,
          smap
        )
      end),
      Enum.map(command_fields, fn entry ->
        elixir_record_encoder(
          command_fields_encode_fn_name(entry),
          String.to_atom(entry["opcode"]),
          entry,
          smap
        )
      end),
      elixir_validation_helpers(),
      "end\n"
    ]
    |> IO.iodata_to_binary()
  end

  @spec encode_fn_name(String.t()) :: String.t()
  defp encode_fn_name(name), do: "encode_#{name}"

  @spec section_encode_fn_name(section()) :: String.t()
  defp section_encode_fn_name(section) do
    "encode_#{section["opcode"]}_#{section["name"]}"
  end

  @spec command_fields_encode_fn_name(command_fields()) :: String.t()
  defp command_fields_encode_fn_name(cf), do: "encode_#{cf["opcode"]}"

  @spec elixir_encode_enum(enum()) :: iodata()
  defp elixir_encode_enum(%{"name" => name} = enum) do
    values = Map.get(enum, "values", [])
    default_byte = enum_default_byte(enum)
    fn_name = "encode_#{name}"

    [
      "  @spec #{fn_name}(atom()) :: non_neg_integer()\n",
      Enum.map(values, fn value ->
        "  def #{fn_name}(:#{value["name"]}), do: #{value["value"]}\n"
      end),
      "  def #{fn_name}(_), do: #{default_byte}\n\n"
    ]
  end

  @spec enum_default_byte(enum()) :: non_neg_integer()
  defp enum_default_byte(%{"default" => default} = enum) when is_binary(default) do
    enum
    |> Map.get("values", [])
    |> Enum.find(fn value -> value["name"] == default end)
    |> Map.fetch!("value")
  end

  defp enum_default_byte(_enum), do: 0

  @spec elixir_record_encoder(String.t(), atom(), map(), %{String.t() => structure()}) ::
          iodata()
  defp elixir_record_encoder(
         fn_name,
         command,
         %{"layout" => "counted_array", "element" => element} = entry,
         smap
       ) do
    count_type = entry["count_type"] || "u16"
    bits = @primitive_sizes[count_type] * 8
    max = integer_max(bits)
    root_path = inspect([String.to_atom(entry["name"])])
    element_encoder = elixir_array_element_encoder(element, smap, "command", "[index | path]")

    [
      "  @spec #{fn_name}([term()]) :: iodata()\n",
      "  def #{fn_name}(items) when is_list(items), do: #{fn_name}(items, #{inspect(command)}, #{root_path})\n\n",
      "  @spec #{fn_name}([term()], atom(), [atom() | non_neg_integer()]) :: iodata()\n",
      "  defp #{fn_name}(items, command, path) when is_list(items) do\n",
      "    count = Enum.count(items)\n",
      "    validate_uint!(command, path, count, #{max})\n",
      "    [<<count::#{bits}>> | Enum.map(Stream.with_index(items), #{element_encoder})]\n",
      "  end\n\n"
    ]
  end

  defp elixir_record_encoder(fn_name, command, entry, smap) do
    base_fields = Map.get(entry, "fields", [])
    root_path = elixir_entry_root_path(entry)

    [
      "  @spec #{fn_name}(map()) :: iodata()\n",
      "  def #{fn_name}(model), do: #{fn_name}(model, #{inspect(command)}, #{inspect(root_path)})\n\n",
      "  @spec #{fn_name}(map(), atom(), [atom() | non_neg_integer()]) :: iodata()\n",
      "  defp #{fn_name}(model, command, path) do\n",
      "    [\n",
      Enum.map(base_fields, fn field ->
        "      #{elixir_encode_field(field, "model", smap, "command", "path")},\n"
      end),
      elixir_encode_conditional_tail(entry, smap),
      "    ]\n",
      "  end\n\n"
    ]
  end

  @spec elixir_encode_conditional_tail(map(), %{String.t() => structure()}) :: iodata()
  defp elixir_encode_conditional_tail(entry, smap) do
    case conditional_tail_fields(entry) do
      [] ->
        []

      tail_fields ->
        [
          "      if #{elixir_guard_expression(entry)} do\n",
          "        [\n",
          Enum.map(tail_fields, fn field ->
            "          #{elixir_encode_field(field, "model", smap, "command", "path")},\n"
          end),
          "        ]\n",
          "      else\n",
          "        []\n",
          "      end\n"
        ]
    end
  end

  @spec elixir_guard_expression(map()) :: String.t()
  defp elixir_guard_expression(entry) do
    guard = conditional_tail_guard(entry) || "true"

    translate_guard(
      guard,
      Enum.map(Map.get(entry, "fields", []), fn field ->
        {field["name"], "Map.fetch!(model, :#{field["name"]})"}
      end)
    )
  end

  @spec elixir_encode_field(
          map(),
          String.t(),
          %{String.t() => structure()},
          String.t(),
          String.t()
        ) :: String.t()
  defp elixir_encode_field(
         %{"name" => name, "type" => "enum", "enum" => enum_name, "repr" => repr},
         source,
         _smap,
         command,
         path
       ) do
    bits = @primitive_sizes[repr] * 8
    value = "encode_#{enum_name}(#{field_read(source, name)})"
    elixir_encode_uint(value, bits, command, field_path(path, name))
  end

  defp elixir_encode_field(%{"name" => name, "type" => type}, source, _smap, command, path)
       when type in ["u8", "u16", "u24", "u32", "u64"] do
    bits = @primitive_sizes[type] * 8
    elixir_encode_uint(field_read(source, name), bits, command, field_path(path, name))
  end

  defp elixir_encode_field(%{"name" => name, "type" => "rgb"}, source, _smap, command, path) do
    elixir_encode_uint(field_read(source, name), 24, command, field_path(path, name))
  end

  defp elixir_encode_field(%{"name" => name, "type" => type}, source, _smap, command, path)
       when type in ["string8", "string16", "string32"] do
    bits = type |> String.replace_prefix("string", "") |> String.to_integer()
    elixir_encode_string(field_read(source, name), bits, command, field_path(path, name))
  end

  defp elixir_encode_field(
         %{"name" => name, "type" => "struct", "element" => element},
         source,
         _smap,
         command,
         path
       ) do
    "#{encode_fn_name(element)}(#{field_read(source, name)}, #{command}, #{field_path(path, name)})"
  end

  defp elixir_encode_field(
         %{
           "name" => name,
           "type" => "counted_array",
           "count_type" => count_type,
           "element" => element
         },
         source,
         smap,
         command,
         path
       ) do
    bits = @primitive_sizes[count_type] * 8
    max = integer_max(bits)
    list = field_read(source, name)
    array_path = field_path(path, name)

    element_encoder =
      elixir_array_element_encoder(element, smap, command, "[index | #{array_path}]")

    "(fn items -> count = Enum.count(items); validate_uint!(#{command}, #{array_path}, count, #{max}); " <>
      "[<<count::#{bits}>> | Enum.map(Stream.with_index(items), #{element_encoder})] end).(#{list})"
  end

  @spec elixir_array_element_encoder(
          String.t(),
          %{String.t() => structure()},
          String.t(),
          String.t()
        ) :: String.t()
  defp elixir_array_element_encoder(element, _smap, command, path)
       when element in ["u8", "u16", "u24", "u32", "u64"] do
    bits = @primitive_sizes[element] * 8
    "fn {value, index} -> #{elixir_encode_uint("value", bits, command, path)} end"
  end

  defp elixir_array_element_encoder("rgb", _smap, command, path) do
    "fn {value, index} -> #{elixir_encode_uint("value", 24, command, path)} end"
  end

  defp elixir_array_element_encoder(element, _smap, command, path)
       when element in ["string8", "string16", "string32"] do
    bits = element |> String.replace_prefix("string", "") |> String.to_integer()
    "fn {value, index} -> #{elixir_encode_string("value", bits, command, path)} end"
  end

  defp elixir_array_element_encoder(element, _smap, command, path) do
    "fn {value, index} -> #{encode_fn_name(element)}(value, #{command}, #{path}) end"
  end

  @spec elixir_encode_uint(String.t(), pos_integer(), String.t(), String.t()) :: String.t()
  defp elixir_encode_uint(expr, bits, command, path) do
    max = integer_max(bits)

    "(fn value -> validate_uint!(#{command}, #{path}, value, #{max}); " <>
      "<<value::#{bits}>> end).(#{expr})"
  end

  @spec elixir_encode_string(String.t(), pos_integer(), String.t(), String.t()) :: String.t()
  defp elixir_encode_string(expr, bits, command, path) do
    max = integer_max(bits)

    "(fn value -> bin = :erlang.iolist_to_binary([value]); " <>
      "validate_uint!(#{command}, #{path}, byte_size(bin), #{max}); " <>
      "<<byte_size(bin)::#{bits}, bin::binary>> end).(#{expr})"
  end

  @spec elixir_validation_helpers() :: iodata()
  defp elixir_validation_helpers do
    [
      "  @spec validate_uint!(atom(), [atom() | non_neg_integer()], term(), non_neg_integer()) :: :ok\n",
      "  defp validate_uint!(_command, _path, value, max)\n",
      "       when is_integer(value) and value >= 0 and value <= max,\n",
      "       do: :ok\n\n",
      "  defp validate_uint!(command, reverse_path, value, max) do\n",
      "    field_path = Enum.reverse(reverse_path)\n",
      "    raise EncodingError,\n",
      "      command: command,\n",
      "      field: Enum.find(reverse_path, &is_atom/1),\n",
      "      field_path: field_path,\n",
      "      actual: value,\n",
      "      min: 0,\n",
      "      max: max\n",
      "  end\n\n"
    ]
  end

  @spec elixir_entry_root_path(map()) :: [atom()]
  defp elixir_entry_root_path(%{"opcode" => _opcode, "name" => name}) do
    [String.to_atom(name)]
  end

  defp elixir_entry_root_path(_entry), do: []

  @spec field_path(String.t(), String.t()) :: String.t()
  defp field_path(path, name), do: "[:#{name} | #{path}]"

  @spec integer_max(pos_integer()) :: pos_integer()
  defp integer_max(bits), do: Bitwise.bsl(1, bits) - 1

  @spec field_read(String.t(), String.t()) :: String.t()
  defp field_read(source, name), do: "Map.fetch!(#{source}, :#{name})"

  @spec constant_name(String.t()) :: String.t()
  defp constant_name(name), do: String.upcase(name)

  @spec hex(non_neg_integer()) :: String.t()
  defp hex(value),
    do: "0x" <> (value |> Integer.to_string(16) |> String.upcase() |> String.pad_leading(2, "0"))
end
