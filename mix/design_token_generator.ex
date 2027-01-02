defmodule Minga.Mix.DesignTokenGenerator do
  @moduledoc """
  Generates the design token sources for Elixir, Swift, and Rust from `docs/design_tokens.toml`.

  The token file names colour roles, the six state words and their shapes, the twist variants and the voice lines. Themes supply colour values; the tokens only name roles and say which theme field or derivation feeds each one. Measurements shared by the native frontends have their own Swift and Rust outputs. Every output is checked in, and CI fails when `mix codegen` changes one.
  """

  @source_path "docs/design_tokens.toml"
  @elixir_path "generated/elixir/design_tokens.ex"
  @swift_path "macos/Packages/MingaProtocol/Sources/MingaProtocol/DesignTokens.generated.swift"
  @rust_path "rust/minga-model/src/generated/design_tokens.rs"
  @swift_metrics_path "macos/Sources/Views/Shared/ChromeMetrics.generated.swift"
  @rust_metrics_path "rust/minga-gtk/src/generated/chrome_metrics.rs"

  # TOML group, Swift declaration, Rust module (nil for a root constant).
  @metric_groups [
    {"spacing", "nonisolated public enum Spacing", "spacing"},
    {"radius", "nonisolated public enum Radius", "radius"},
    {"empty_state", "extension EmptyStateMetrics", nil},
    {"list_drawer", "extension ListDrawerMetrics", "list_drawer"},
    {"list_drawer_fill", "extension ListDrawerFill", "list_drawer"},
    {"pane_header", "nonisolated public enum PaneHeaderMetrics", "pane_header"},
    {"header_bar", "nonisolated public enum HeaderBarMetrics", "header_bar"},
    {"modeline", "extension ModelineMetrics", "modeline"},
    {"task_review", "public enum TaskReviewMetrics", "task_review"},
    {"task_review_fit", "extension TaskReviewFit", "task_review"},
    {"conversation", "extension ConversationMetrics", "conversation"},
    {"act_menu", "enum ActMenuMetrics", "act_menu"}
  ]

  @role_slot_range 0x70..0x8F
  @shapes ~w(orbit halo_dot hollow_dot circled_cross solid_dot)
  @voice_lines ~w(welcome done farewell)
  @id_pattern ~r/^[a-z][a-z0-9_]*$/

  @type role_source ::
          {:fields, [{String.t(), String.t()}, ...]} | {:mix, String.t(), String.t(), 0..100}

  @type role :: %{
          id: String.t(),
          slot: non_neg_integer(),
          source: role_source(),
          means: String.t()
        }

  @type state :: %{
          id: String.t(),
          wire: pos_integer(),
          word: String.t(),
          shape: String.t(),
          role: String.t(),
          tui_glyph: String.t(),
          tui_frames: [String.t()],
          accessibility_label: String.t()
        }

  @type agent_status :: %{id: String.t(), wire: byte(), state: String.t() | nil}

  @type twist :: %{
          id: String.t(),
          mark: String.t(),
          tui_glyph: String.t(),
          strand: String.t(),
          shade: String.t() | nil
        }

  @type tokens :: %{
          roles: [role()],
          states: [state()],
          agent_statuses: [agent_status()],
          twist: [twist()],
          voice: [{String.t(), String.t()}],
          chrome_metrics: map()
        }

  @type output :: {Path.t(), String.t()}

  @doc "Writes every generated source, or raises with the stale paths when `--check` is given."
  @spec run([String.t()]) :: :ok
  def run(args) do
    outputs = outputs(load!())

    if "--check" in args do
      check_outputs!(outputs)
    else
      Enum.each(outputs, fn {path, contents} -> write_if_changed!(path, contents) end)
    end
  end

  @spec source_path() :: Path.t()
  def source_path, do: @source_path

  @spec generated_paths() :: [Path.t()]
  def generated_paths,
    do: [@elixir_path, @swift_path, @rust_path, @swift_metrics_path, @rust_metrics_path]

  @doc "Reads and validates the token file."
  @spec load!(Path.t()) :: tokens()
  def load!(path \\ @source_path) do
    case path |> File.read!() |> Toml.decode() do
      {:ok, raw} -> parse!(raw)
      {:error, reason} -> Mix.raise("Failed to parse #{path}: #{inspect(reason)}")
    end
  end

  @doc "Validates decoded TOML and normalizes it into the token map the renderers use."
  @spec parse!(map()) :: tokens()
  def parse!(raw) when is_map(raw) do
    roles = parse_list!(raw, "color_roles", &parse_role!/1)
    role_ids = unique_ids!(roles, "color_roles")
    validate_slots!(roles)
    Enum.each(roles, &validate_role_refs!(&1, role_ids))

    states = parse_list!(raw, "states", &parse_state!(&1, role_ids))
    state_ids = unique_ids!(states, "states")
    validate_wires!(states, "states")

    agent_statuses = parse_list!(raw, "agent_statuses", &parse_agent_status!(&1, state_ids))
    unique_ids!(agent_statuses, "agent_statuses")
    validate_wires!(agent_statuses, "agent_statuses")

    unless Enum.any?(agent_statuses, &(&1.id == "idle")) do
      invalid!("agent_statuses must define idle, the status unknown statuses encode as")
    end

    twist = parse_list!(raw, "twist", &parse_twist!(&1, role_ids))
    unique_ids!(twist, "twist")

    %{
      roles: roles,
      states: states,
      agent_statuses: agent_statuses,
      twist: twist,
      voice: parse_voice!(Map.get(raw, "voice")),
      chrome_metrics: Map.fetch!(raw, "chrome_metrics")
    }
  end

  @doc "Renders every generated source for a validated token map."
  @spec outputs(tokens()) :: [output()]
  def outputs(tokens) do
    [
      {@elixir_path, elixir_file(tokens)},
      {@swift_path, swift_file(tokens)},
      {@rust_path, rust_file(tokens)},
      {@swift_metrics_path, swift_metrics_file(tokens.chrome_metrics)},
      {@rust_metrics_path, rust_metrics_file(tokens.chrome_metrics)}
    ]
  end

  # ── Validation ─────────────────────────────────────────────────────────────

  @spec parse_list!(map(), String.t(), (map() -> entry)) :: [entry] when entry: map()
  defp parse_list!(raw, key, parse) do
    case Map.get(raw, key) do
      [_ | _] = entries -> Enum.map(entries, parse)
      other -> invalid!("#{key} must be a non-empty array of tables, got #{inspect(other)}")
    end
  end

  @spec parse_role!(map()) :: role()
  defp parse_role!(%{"id" => id, "slot" => slot, "means" => means} = raw) do
    validate_id!(id, "color_roles")

    unless is_integer(slot) and slot in @role_slot_range do
      invalid!("colour role #{id} slot must be in 0x70..0x8F, got #{inspect(slot)}")
    end

    unless is_binary(means) and means != "" do
      invalid!("colour role #{id} needs a `means` description")
    end

    %{
      id: id,
      slot: slot,
      source: parse_source!(id, raw),
      means: means
    }
  end

  defp parse_role!(raw), do: invalid!("colour role needs id, slot and means: #{inspect(raw)}")

  @spec parse_source!(String.t(), map()) :: role_source()
  defp parse_source!(id, %{"source" => source} = raw) when is_binary(source) do
    if Map.has_key?(raw, "mix"), do: invalid!("colour role #{id} has both source and mix")

    fallbacks =
      case Map.get(raw, "fallback") do
        nil ->
          []

        fallback when is_binary(fallback) ->
          [fallback]

        other ->
          invalid!("colour role #{id} fallback must be section.field, got #{inspect(other)}")
      end

    {:fields, Enum.map([source | fallbacks], &parse_field!(id, &1))}
  end

  defp parse_source!(_id, %{"mix" => mix, "over" => over, "percent" => percent})
       when is_binary(mix) and is_binary(over) and is_integer(percent) and percent in 0..100 do
    {:mix, mix, over, percent}
  end

  defp parse_source!(id, _raw) do
    invalid!("colour role #{id} needs a source, or mix, over and percent (0..100)")
  end

  @spec parse_field!(String.t(), String.t()) :: {String.t(), String.t()}
  defp parse_field!(id, path) do
    case String.split(path, ".") do
      [section, field] when section != "" and field != "" ->
        validate_id!(section, "colour role #{id} source section")
        validate_id!(field, "colour role #{id} source field")
        {section, field}

      _ ->
        invalid!("colour role #{id} source must be section.field, got #{inspect(path)}")
    end
  end

  @spec validate_role_refs!(role(), MapSet.t(String.t())) :: :ok
  defp validate_role_refs!(%{id: id} = role, role_ids) do
    refs =
      case role.source do
        {:mix, mix, over, _percent} -> [mix, over]
        {:fields, _fields} -> []
      end

    Enum.each(refs, &validate_role_ref!(&1, role_ids, "colour role #{id}"))
  end

  @spec validate_slots!([role()]) :: :ok
  defp validate_slots!(roles) do
    roles
    |> Enum.group_by(& &1.slot, & &1.id)
    |> Enum.each(fn
      {_slot, [_id]} -> :ok
      {slot, ids} -> invalid!("slot 0x#{hex(slot)} is shared by #{Enum.join(ids, ", ")}")
    end)
  end

  @spec parse_state!(map(), MapSet.t(String.t())) :: state()
  defp parse_state!(
         %{
           "id" => id,
           "wire" => wire,
           "word" => word,
           "shape" => shape,
           "role" => role,
           "tui_glyph" => glyph,
           "accessibility_label" => label
         } = raw,
         role_ids
       ) do
    validate_id!(id, "states")
    Enum.each([word, glyph, label], &validate_text!(&1, "state #{id}"))

    unless is_integer(wire) and wire in 1..255 do
      invalid!("state #{id} wire must be a byte from 1 to 255, got #{inspect(wire)}")
    end

    unless shape in @shapes do
      invalid!("state #{id} shape must be one of #{inspect(@shapes)}, got #{inspect(shape)}")
    end

    validate_role_ref!(role, role_ids, "state #{id}")
    frames = Map.get(raw, "tui_frames", [glyph])
    Enum.each(frames, &validate_text!(&1, "state #{id} tui_frames"))

    %{
      id: id,
      wire: wire,
      word: word,
      shape: shape,
      role: role,
      tui_glyph: glyph,
      tui_frames: frames,
      accessibility_label: label
    }
  end

  defp parse_state!(raw, _role_ids) do
    invalid!(
      "state needs id, wire, word, shape, role, tui_glyph and accessibility_label: #{inspect(raw)}"
    )
  end

  @spec parse_agent_status!(map(), MapSet.t(String.t())) :: agent_status()
  defp parse_agent_status!(%{"id" => id, "wire" => wire} = raw, state_ids)
       when is_integer(wire) and wire in 0..255 do
    validate_id!(id, "agent_statuses")
    state = Map.get(raw, "state")

    if state != nil and not MapSet.member?(state_ids, state) do
      invalid!("agent status #{id} names unknown state #{inspect(state)}")
    end

    %{id: id, wire: wire, state: state}
  end

  defp parse_agent_status!(raw, _state_ids) do
    invalid!("agent status needs an id and a wire byte: #{inspect(raw)}")
  end

  @spec validate_wires!([%{id: String.t(), wire: byte()}], String.t()) :: :ok
  defp validate_wires!(entries, label) do
    entries
    |> Enum.group_by(& &1.wire, & &1.id)
    |> Enum.each(fn
      {_wire, [_id]} -> :ok
      {wire, ids} -> invalid!("#{label} wire byte #{wire} is shared by #{Enum.join(ids, ", ")}")
    end)
  end

  @spec parse_twist!(map(), MapSet.t(String.t())) :: twist()
  defp parse_twist!(
         %{"id" => id, "mark" => mark, "tui_glyph" => glyph, "strand" => strand} = raw,
         role_ids
       ) do
    validate_id!(id, "twist")
    Enum.each([mark, glyph], &validate_text!(&1, "twist #{id}"))
    validate_role_ref!(strand, role_ids, "twist #{id}")
    shade = Map.get(raw, "shade")
    if shade, do: validate_role_ref!(shade, role_ids, "twist #{id}")

    %{id: id, mark: mark, tui_glyph: glyph, strand: strand, shade: shade}
  end

  defp parse_twist!(raw, _role_ids) do
    invalid!("twist needs id, mark, tui_glyph and strand: #{inspect(raw)}")
  end

  @spec parse_voice!(term()) :: [{String.t(), String.t()}]
  defp parse_voice!(%{} = voice) do
    if Enum.sort(Map.keys(voice)) != Enum.sort(@voice_lines) do
      invalid!("[voice] must define exactly #{Enum.join(@voice_lines, ", ")}")
    end

    Enum.map(@voice_lines, fn line ->
      validate_text!(voice[line], "voice.#{line}")
      {line, voice[line]}
    end)
  end

  defp parse_voice!(other), do: invalid!("[voice] must be a table, got #{inspect(other)}")

  @spec unique_ids!([%{id: String.t()}], String.t()) :: MapSet.t(String.t())
  defp unique_ids!(entries, label) do
    Enum.reduce(entries, MapSet.new(), fn %{id: id}, seen ->
      if MapSet.member?(seen, id), do: invalid!("duplicate #{label} id #{inspect(id)}")
      MapSet.put(seen, id)
    end)
  end

  @spec validate_role_ref!(term(), MapSet.t(String.t()), String.t()) :: :ok
  defp validate_role_ref!(ref, role_ids, owner) do
    if MapSet.member?(role_ids, ref) do
      :ok
    else
      invalid!("#{owner} names unknown colour role #{inspect(ref)}")
    end
  end

  @spec validate_id!(term(), String.t()) :: :ok
  defp validate_id!(id, owner) do
    if is_binary(id) and Regex.match?(@id_pattern, id) do
      :ok
    else
      invalid!("#{owner} id must be snake_case, got #{inspect(id)}")
    end
  end

  @spec validate_text!(term(), String.t()) :: :ok
  defp validate_text!(text, owner) do
    if is_binary(text) and text != "" and not String.contains?(text, ["\"", "\\", "\n"]) do
      :ok
    else
      invalid!("#{owner} needs a plain non-empty string without quotes, got #{inspect(text)}")
    end
  end

  @spec invalid!(String.t()) :: no_return()
  defp invalid!(message), do: Mix.raise("Invalid #{@source_path}: #{message}")

  # ── Writing ────────────────────────────────────────────────────────────────

  @spec write_if_changed!(Path.t(), String.t()) :: :ok
  defp write_if_changed!(path, contents) do
    File.mkdir_p!(Path.dirname(path))

    case File.read(path) do
      {:ok, ^contents} -> :ok
      _other -> File.write!(path, contents)
    end
  end

  @spec check_outputs!([output()]) :: :ok
  defp check_outputs!(outputs) do
    case Enum.reject(outputs, fn {path, contents} -> File.read(path) == {:ok, contents} end) do
      [] ->
        :ok

      stale ->
        paths = Enum.map_join(stale, "\n", fn {path, _} -> "  - #{path}" end)
        Mix.raise("Design token sources are out of date. Run `mix codegen`.\n#{paths}")
    end
  end

  # ── Elixir ─────────────────────────────────────────────────────────────────

  @spec elixir_file(tokens()) :: String.t()
  defp elixir_file(tokens) do
    role_ids = Enum.map(tokens.roles, & &1.id)
    state_ids = Enum.map(tokens.states, & &1.id)
    twist_ids = Enum.map(tokens.twist, & &1.id)
    agent_status_ids = Enum.map(tokens.agent_statuses, & &1.id)

    source = """
    defmodule Minga.Design.Tokens do
      @moduledoc \"\"\"
      Design tokens: colour roles, state words and shapes, twist variants and voice lines.

      Generated from `#{@source_path}` by `mix codegen`. Do not edit by hand.

      Tokens name roles, never colour values. `MingaEditor.UI.Theme.role_color/2` resolves a role to the active theme's value. Tests assert by these names (`:needs_you`, `:working`) rather than by hex values.
      \"\"\"

      @typedoc "A colour role id."
      @type color_role :: #{atom_union(role_ids)}

      @typedoc "One of the six state ids."
      @type state_id :: #{atom_union(state_ids)}

      @typedoc "A state's shape. Waiting and Stopped share the hollow dot."
      @type state_shape :: #{atom_union(@shapes)}

      @typedoc "An Agent status the BEAM reports, as `MingaEditor.Agent.WorkspaceStatus` resolves it or a workspace stores it."
      @type agent_status :: #{atom_union(agent_status_ids)}

      @typedoc "A twist variant id."
      @type twist_variant :: #{atom_union(twist_ids)}

      @typedoc "A voice line id."
      @type voice_line :: #{atom_union(@voice_lines)}

      @typedoc "Where a role's colour comes from: the first non-nil theme field in a list, or a mix of one role over another at a percentage."
      @type role_source ::
              {:fields, [{section :: atom(), field :: atom()}, ...]}
              | {:mix, color_role(), over :: color_role(), percent :: 0..100}

      @typedoc "A colour role token."
      @type role_token :: %{
              id: color_role(),
              slot: byte(),
              source: role_source()
            }

      @typedoc "A state token."
      @type state_token :: %{
              id: state_id(),
              word: String.t(),
              shape: state_shape(),
              role: color_role(),
              tui_glyph: String.t(),
              tui_frames: [String.t()],
              accessibility_label: String.t()
            }

      @typedoc "A twist variant token. `shade` is nil when the variant has one strand."
      @type twist_token :: %{
              id: twist_variant(),
              mark: String.t(),
              tui_glyph: String.t(),
              strand: color_role(),
              shade: color_role() | nil
            }

      @doc "Every colour role id, in token-file order."
      @spec color_roles() :: [color_role()]
      def color_roles, do: #{inspect(atoms(role_ids))}

      @doc "The token for one colour role."
      @spec color_role(color_role()) :: role_token()
    #{Enum.map_join(tokens.roles, "\n", &elixir_role_clause/1)}

      @doc "The gui_theme slot ID that carries a colour role."
      @spec color_role_slot(color_role()) :: byte()
      def color_role_slot(role), do: color_role(role).slot

      @doc "Every state id, in token-file order."
      @spec state_ids() :: [state_id()]
      def state_ids, do: #{inspect(atoms(state_ids))}

      @doc "The token for one state."
      @spec state(state_id()) :: state_token()
    #{Enum.map_join(tokens.states, "\n", &elixir_state_clause/1)}

      @doc "The word a state is shown with."
      @spec state_word(state_id()) :: String.t()
      def state_word(state), do: state(state).word

      @doc "The colour role a state is drawn in."
      @spec state_role(state_id()) :: color_role()
      def state_role(state), do: state(state).role

      @doc "The byte a GUI section carries for a state; 0 means no state."
      @spec state_wire(state_id() | nil) :: byte()
    #{Enum.map_join(tokens.states, "\n", &"  def state_wire(:#{&1.id}), do: #{&1.wire}")}
      def state_wire(nil), do: 0

      @doc "Every Agent status, in token-file order."
      @spec agent_statuses() :: [agent_status()]
      def agent_statuses, do: #{inspect(atoms(agent_status_ids))}

      @doc "The Agent status byte gui_status_bar and gui_agent_chat carry; unknown statuses and nil encode as idle."
      @spec agent_status_wire(agent_status() | atom() | nil) :: byte()
    #{Enum.map_join(tokens.agent_statuses, "\n", &"  def agent_status_wire(:#{&1.id}), do: #{&1.wire}")}
      def agent_status_wire(_status), do: #{Enum.find(tokens.agent_statuses, &(&1.id == "idle")).wire}

      @doc \"\"\"
      The state an Agent status speaks as, or nil when it shows none.

      Every surface that shows Minga's state reads it through this table, in Elixir, Swift and Rust, so no two surfaces name the same status differently.
      \"\"\"
      @spec agent_status_state(agent_status() | atom() | nil) :: state_id() | nil
    #{Enum.map_join(tokens.agent_statuses, "\n", &"  def agent_status_state(:#{&1.id}), do: #{elixir_optional_atom(&1.state)}")}
      def agent_status_state(_status), do: nil

      @doc "Every twist variant id, in token-file order."
      @spec twist_variants() :: [twist_variant()]
      def twist_variants, do: #{inspect(atoms(twist_ids))}

      @doc "The token for one twist variant."
      @spec twist(twist_variant()) :: twist_token()
    #{Enum.map_join(tokens.twist, "\n", &elixir_twist_clause/1)}

      @doc "One of the three voice lines."
      @spec voice(voice_line()) :: String.t()
    #{Enum.map_join(tokens.voice, "\n", fn {line, text} -> "  def voice(:#{line}), do: #{inspect(text)}" end)}
    end
    """

    header = "# Code generated by mix codegen from #{@source_path}. DO NOT EDIT.\n\n"
    header <> IO.iodata_to_binary(Code.format_string!(source)) <> "\n"
  end

  @spec elixir_role_clause(role()) :: String.t()
  defp elixir_role_clause(role) do
    source =
      case role.source do
        {:fields, fields} ->
          "{:fields, [" <>
            Enum.map_join(fields, ", ", fn {section, field} -> "{:#{section}, :#{field}}" end) <>
            "]}"

        {:mix, mix, over, percent} ->
          "{:mix, :#{mix}, :#{over}, #{percent}}"
      end

    "  def color_role(:#{role.id}), do: %{id: :#{role.id}, slot: 0x#{hex(role.slot)}, source: #{source}}"
  end

  @spec elixir_state_clause(state()) :: String.t()
  defp elixir_state_clause(state) do
    "  def state(:#{state.id}), do: %{id: :#{state.id}, word: #{inspect(state.word)}, shape: :#{state.shape}, role: :#{state.role}, tui_glyph: #{inspect(state.tui_glyph)}, tui_frames: #{inspect(state.tui_frames)}, accessibility_label: #{inspect(state.accessibility_label)}}"
  end

  @spec elixir_optional_atom(String.t() | nil) :: String.t()
  defp elixir_optional_atom(nil), do: "nil"
  defp elixir_optional_atom(id), do: ":#{id}"

  @spec elixir_twist_clause(twist()) :: String.t()
  defp elixir_twist_clause(twist) do
    shade = if twist.shade, do: ":#{twist.shade}", else: "nil"

    "  def twist(:#{twist.id}), do: %{id: :#{twist.id}, mark: #{inspect(twist.mark)}, tui_glyph: #{inspect(twist.tui_glyph)}, strand: :#{twist.strand}, shade: #{shade}}"
  end

  @spec atom_union([String.t()]) :: String.t()
  defp atom_union(ids), do: Enum.map_join(ids, " | ", &":#{&1}")

  @spec atoms([String.t()]) :: [atom()]
  defp atoms(ids), do: Enum.map(ids, &String.to_atom/1)

  # ── Swift ──────────────────────────────────────────────────────────────────

  @spec swift_file(tokens()) :: String.t()
  defp swift_file(tokens) do
    """
    // Code generated by mix codegen from #{@source_path}. DO NOT EDIT.
    //
    // Tokens name roles, never colour values. The BEAM sends each role's colour in the gui_theme slot named by its raw value; ThemeColors resolves a role to a Color.

    /// A colour role. The raw value is the gui_theme slot that carries the role's colour.
    public enum ColorRole: UInt8, CaseIterable, Sendable {
    #{Enum.map_join(tokens.roles, "\n", &"    case #{camel(&1.id)} = 0x#{hex(&1.slot)}")}

        /// The role's id in the token file.
        public var id: String {
            switch self {
    #{Enum.map_join(tokens.roles, "\n", &"        case .#{camel(&1.id)}: #{swift_string(&1.id)}")}
            }
        }
    }

    /// A state's shape. Waiting and Stopped share the hollow dot; the word tells them apart.
    public enum StateShape: String, CaseIterable, Sendable {
    #{Enum.map_join(@shapes, "\n", &swift_raw_case/1)}
    }

    /// One of the six states Minga can be in.
    public enum SpineState: String, CaseIterable, Sendable {
    #{Enum.map_join(tokens.states, "\n", &swift_raw_case(&1.id))}

        /// The word the state is shown with.
        public var word: String {
            switch self {
    #{swift_state_cases(tokens.states, &swift_string(&1.word))}
            }
        }

        /// The colour role the state is drawn in.
        public var role: ColorRole {
            switch self {
    #{swift_state_cases(tokens.states, &".#{camel(&1.role)}")}
            }
        }

        /// The state's shape.
        public var shape: StateShape {
            switch self {
    #{swift_state_cases(tokens.states, &".#{camel(&1.shape)}")}
            }
        }

        /// The TUI glyph for the state, shared so both frontends agree.
        public var tuiGlyph: String {
            switch self {
    #{swift_state_cases(tokens.states, &swift_string(&1.tui_glyph))}
            }
        }

        /// The VoiceOver label for the state's mark.
        public var accessibilityLabel: String {
            switch self {
    #{swift_state_cases(tokens.states, &swift_string(&1.accessibility_label))}
            }
        }

        /// The state a GUI section's state byte names, or nil for 0 (no state) and unknown bytes.
        public init?(wire: UInt8) {
            switch wire {
    #{Enum.map_join(tokens.states, "\n", &"        case #{&1.wire}: self = .#{camel(&1.id)}")}
            default: return nil
            }
        }

        /// The state an Agent status byte (gui_status_bar or gui_agent_chat) speaks as, or nil when it shows none.
        public init?(agentStatus wire: UInt8) {
            switch wire {
    #{tokens.agent_statuses |> Enum.filter(& &1.state) |> Enum.map_join("\n", &"        case #{&1.wire}: self = .#{camel(&1.state)} // #{&1.id}")}
            default: return nil
            }
        }
    }

    /// A variant of the twist mark in the code gutter.
    public enum TwistVariant: String, CaseIterable, Sendable {
    #{Enum.map_join(tokens.twist, "\n", &swift_raw_case(&1.id))}

        /// The role of the light strand.
        public var strand: ColorRole {
            switch self {
    #{Enum.map_join(tokens.twist, "\n", &"        case .#{camel(&1.id)}: .#{camel(&1.strand)}")}
            }
        }

        /// The role of the shade strand, or nil when the variant has one strand.
        public var shade: ColorRole? {
            switch self {
    #{Enum.map_join(tokens.twist, "\n", &"        case .#{camel(&1.id)}: #{swift_optional_role(&1.shade)}")}
            }
        }

        /// The TUI glyph for the variant.
        public var tuiGlyph: String {
            switch self {
    #{Enum.map_join(tokens.twist, "\n", &"        case .#{camel(&1.id)}: #{swift_string(&1.tui_glyph)}")}
            }
        }

        /// The vector source for the native gutter, embedded from the canonical design asset.
        public var svg: String {
            switch self {
    #{Enum.map_join(tokens.twist, "\n", &swift_twist_svg/1)}
            }
        }
    }

    /// Minga's voice: three lines and no more.
    public enum Voice {
    #{Enum.map_join(tokens.voice, "\n", fn {line, text} -> "    public static let #{camel(line)} = #{swift_string(text)}" end)}
    }
    """
  end

  @spec swift_state_cases([state()], (state() -> String.t())) :: String.t()
  defp swift_state_cases(states, value) do
    Enum.map_join(states, "\n", &"        case .#{camel(&1.id)}: #{value.(&1)}")
  end

  @spec swift_raw_case(String.t()) :: String.t()
  defp swift_raw_case(id) do
    case camel(id) do
      ^id -> "    case #{id}"
      name -> "    case #{name} = #{swift_string(id)}"
    end
  end

  @spec swift_twist_svg(twist()) :: String.t()
  defp swift_twist_svg(twist) do
    svg = twist.mark |> File.read!() |> String.trim()
    ~s(        case .#{camel(twist.id)}: ##"#{svg}"##)
  end

  @spec swift_optional_role(String.t() | nil) :: String.t()
  defp swift_optional_role(nil), do: "nil"
  defp swift_optional_role(role), do: ".#{camel(role)}"

  @spec swift_string(String.t()) :: String.t()
  defp swift_string(text), do: ~s("#{text}")

  # ── Rust ───────────────────────────────────────────────────────────────────

  @spec rust_file(tokens()) :: String.t()
  defp rust_file(tokens) do
    """
    // Code generated by mix codegen from #{@source_path}. DO NOT EDIT.

    //! The design tokens: colour roles, the six states and their shapes, twist variants and voice lines. Tokens name roles, never colour values; a theme supplies the values. Every frontend written in Rust draws from this one file, so a GTK and a terminal frontend agree on every word, shape and role.

    /// A colour role. Its slot is the `gui_theme` slot that carries the role's colour.
    #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
    pub enum ColorRole {
    #{Enum.map_join(tokens.roles, "\n", &"    /// #{&1.means}.\n    #{pascal(&1.id)},")}
    }

    impl ColorRole {
        /// Every colour role in token-file order.
        pub const ALL: [ColorRole; #{length(tokens.roles)}] = [#{Enum.map_join(tokens.roles, ", ", &"ColorRole::#{pascal(&1.id)}")}];

        /// The `gui_theme` slot that carries this role's colour.
        pub const fn slot(self) -> u8 {
            match self {
    #{Enum.map_join(tokens.roles, "\n", &"            ColorRole::#{pascal(&1.id)} => 0x#{hex(&1.slot)},")}
            }
        }

        /// The role's id in the token file.
        pub const fn id(self) -> &'static str {
            match self {
    #{Enum.map_join(tokens.roles, "\n", &"            ColorRole::#{pascal(&1.id)} => #{inspect(&1.id)},")}
            }
        }

        /// The role a `gui_theme` slot carries, or `None` for any other slot.
        pub const fn from_slot(slot: u8) -> Option<ColorRole> {
            match slot {
    #{Enum.map_join(tokens.roles, "\n", &"            0x#{hex(&1.slot)} => Some(ColorRole::#{pascal(&1.id)}),")}
                _ => None,
            }
        }
    }

    /// A state's shape. Waiting and Stopped share the hollow dot.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum StateShape {
    #{Enum.map_join(@shapes, "\n", &"    #{pascal(&1)},")}
    }

    /// One of the six states Minga can be in.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum SpineState {
    #{Enum.map_join(tokens.states, "\n", &"    #{pascal(&1.id)},")}
    }

    /// Everything a frontend draws for a state.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub struct StateToken {
        pub id: &'static str,
        pub word: &'static str,
        pub shape: StateShape,
        pub role: ColorRole,
        pub glyph: &'static str,
        pub frames: &'static [&'static str],
        pub accessibility_label: &'static str,
    }

    impl SpineState {
        /// Every state in token-file order.
        pub const ALL: [SpineState; #{length(tokens.states)}] = [#{Enum.map_join(tokens.states, ", ", &"SpineState::#{pascal(&1.id)}")}];

        /// The state's token.
        pub const fn token(self) -> StateToken {
            match self {
    #{Enum.map_join(tokens.states, "\n", &rust_state_case/1)}
            }
        }

        /// The state a GUI section's state byte names; `None` for 0 (no state) and unknown bytes.
        pub const fn from_wire(wire: u8) -> Option<SpineState> {
            match wire {
    #{Enum.map_join(tokens.states, "\n", &"            #{&1.wire} => Some(SpineState::#{pascal(&1.id)}),")}
                _ => None,
            }
        }

        /// The state an Agent status byte (`gui_status_bar` or `gui_agent_chat`) speaks as; `None` when it shows none.
        pub const fn from_agent_status(wire: u8) -> Option<SpineState> {
            match wire {
    #{tokens.agent_statuses |> Enum.filter(& &1.state) |> Enum.map_join("\n", &"            #{&1.wire} => Some(SpineState::#{pascal(&1.state)}), // #{&1.id}")}
                _ => None,
            }
        }
    }

    /// A variant of the twist mark in the code gutter.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum TwistVariant {
    #{Enum.map_join(tokens.twist, "\n", &"    #{pascal(&1.id)},")}
    }

    /// The terminal drawing of a twist variant: the glyph in the strand role over the shade role. `shade` is `None` when the variant draws on the gutter background.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub struct TwistToken {
        pub id: &'static str,
        pub glyph: &'static str,
        pub strand: ColorRole,
        pub shade: Option<ColorRole>,
    }

    impl TwistVariant {
        /// Every twist variant in token-file order.
        pub const ALL: [TwistVariant; #{length(tokens.twist)}] = [#{Enum.map_join(tokens.twist, ", ", &"TwistVariant::#{pascal(&1.id)}")}];

        /// The variant's token.
        pub const fn token(self) -> TwistToken {
            match self {
    #{Enum.map_join(tokens.twist, "\n", &rust_twist_case/1)}
            }
        }
    }

    // Voice lines: three and no more.
    #{Enum.map_join(tokens.voice, "\n", fn {line, text} -> "pub const VOICE_#{String.upcase(line)}: &str = #{inspect(text)};" end)}
    """
  end

  @spec rust_state_case(state()) :: String.t()
  defp rust_state_case(state) do
    frames = Enum.map_join(state.tui_frames, ", ", &inspect/1)

    "            SpineState::#{pascal(state.id)} => StateToken { id: #{inspect(state.id)}, word: #{inspect(state.word)}, shape: StateShape::#{pascal(state.shape)}, role: ColorRole::#{pascal(state.role)}, glyph: #{inspect(state.tui_glyph)}, frames: &[#{frames}], accessibility_label: #{inspect(state.accessibility_label)} },"
  end

  @spec rust_twist_case(twist()) :: String.t()
  defp rust_twist_case(twist) do
    shade =
      case twist.shade do
        nil -> "None"
        shade -> "Some(ColorRole::#{pascal(shade)})"
      end

    "            TwistVariant::#{pascal(twist.id)} => TwistToken { id: #{inspect(twist.id)}, glyph: #{inspect(twist.tui_glyph)}, strand: ColorRole::#{pascal(twist.strand)}, shade: #{shade} },"
  end

  # ── Native chrome metrics ───────────────────────────────────────────────────

  defp swift_metrics_file(metrics) do
    steps =
      Enum.map_join(metrics["type_steps"], "\n", fn %{"id" => id, "points" => points} ->
        "        case #{camel(id)} = #{points}"
      end)

    groups =
      Enum.map_join(@metric_groups, "\n\n", fn {group, declaration, _module} ->
        access =
          if group in ["list_drawer", "list_drawer_fill", "act_menu"], do: "", else: "public "

        fields = render_metrics(metrics, group, &swift_metric(&1, &2, access))
        "#{declaration} {\n#{fields}\n}"
      end)

    """
    // Generated by `mix codegen` from #{@source_path}. Do not edit.
    import Foundation

    extension Typography {
        /// Named point sizes, including display-only sizes that must not shrink to body text.
        nonisolated public enum Step: CGFloat, Sendable {
    #{steps}
        }
    }

    #{groups}
    """
  end

  defp rust_metrics_file(metrics) do
    steps = metrics["type_steps"]
    variants = Enum.map_join(steps, "\n", &"    #{pascal(&1["id"])},")
    all = Enum.map_join(steps, "\n", &"        Self::#{pascal(&1["id"])},")

    sizes =
      Enum.map_join(steps, "\n", &"            Self::#{pascal(&1["id"])} => #{&1["points"]},")

    names =
      Enum.map_join(
        steps,
        "\n",
        &"            Self::#{pascal(&1["id"])} => #{inspect(&1["id"])},"
      )

    groups =
      @metric_groups
      |> Enum.map(&elem(&1, 2))
      |> Enum.uniq()
      |> Enum.map_join("\n\n", fn module ->
        fields =
          for {group, _, ^module} <- @metric_groups do
            render_metrics(metrics, group, &rust_metric(group, &1, &2, module))
          end
          |> Enum.join("\n")

        if module, do: "pub mod #{module} {\n#{fields}\n}", else: fields
      end)

    """
    // Generated by `mix codegen` from #{@source_path}. Do not edit.

    /// A named chrome text size in CSS pixels.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum TypeStep {
    #{variants}
    }

    impl TypeStep {
        /// Every size in scale order.
        pub const ALL: [Self; #{length(steps)}] = [
    #{all}
        ];

        pub const fn px(self) -> u32 {
            match self {
    #{sizes}
            }
        }

        /// Style class suffix, as in `minga-text-body`.
        pub const fn name(self) -> &'static str {
            match self {
    #{names}
            }
        }
    }

    #{groups}
    """
  end

  defp render_metrics(metrics, group, render) do
    metrics
    |> Map.fetch!(group)
    |> Enum.sort()
    |> Enum.map_join("\n", fn {id, value} -> render.(id, value) end)
  end

  defp swift_metric(id, value, access) do
    {type, expression} =
      case value do
        %{"css_px" => points} -> {"CGFloat", to_string(points)}
        %{"fraction" => fraction} -> {"CGFloat", to_string(fraction)}
        %{"opacity" => opacity} -> {"Double", to_string(opacity)}
        %{"count" => count} -> {"Int", to_string(count)}
        points -> {"CGFloat", metric_points(points, &swift_metric_ref/2)}
      end

    "    #{access}static let #{camel(id)}: #{type} = #{expression}"
  end

  defp rust_metric(group, id, value, module) do
    {type, expression} =
      case value do
        %{"css_px" => points} -> {"&str", inspect("#{points}px")}
        %{"fraction" => fraction} -> {"f64", Float.to_string(fraction / 1)}
        %{"opacity" => opacity} -> {"f64", Float.to_string(opacity / 1)}
        %{"count" => count} -> {"usize", to_string(count)}
        points -> {"u32", metric_points(points, &rust_metric_ref/2)}
      end

    indent = if module, do: "    ", else: ""
    "#{indent}pub const #{rust_metric_name(group, id, type)}: #{type} = #{expression};"
  end

  defp metric_points(points, _resolve) when is_integer(points), do: Integer.to_string(points)

  defp metric_points(expression, resolve) when is_binary(expression) do
    case String.split(expression) do
      [ref] ->
        metric_ref(ref, resolve)

      [left, op, right] when op in ["+", "-"] ->
        "#{metric_ref(left, resolve)} #{op} #{metric_ref(right, resolve)}"

      _ ->
        invalid!("invalid chrome measurement: #{inspect(expression)}")
    end
  end

  defp metric_ref(ref, resolve) do
    case String.split(ref, ".") do
      [group, id] -> resolve.(group, id)
      _ -> invalid!("invalid chrome measurement reference: #{inspect(ref)}")
    end
  end

  defp swift_metric_ref("type_steps", id), do: "Typography.Step.#{camel(id)}.rawValue"

  defp swift_metric_ref(group, id) do
    {^group, declaration, _module} = List.keyfind(@metric_groups, group, 0)
    "#{declaration |> String.split() |> List.last()}.#{camel(id)}"
  end

  defp rust_metric_ref("type_steps", id), do: "super::TypeStep::#{pascal(id)}.px()"

  defp rust_metric_ref(group, id) do
    {^group, _declaration, module} = List.keyfind(@metric_groups, group, 0)
    "super::#{module}::#{rust_metric_name(group, id, "u32")}"
  end

  defp rust_metric_name("empty_state", "action_pitch", _type), do: "ROW_PITCH"
  defp rust_metric_name("list_drawer_fill", id, _type), do: "FILL_#{String.upcase(id)}"

  defp rust_metric_name(group, id, type)
       when group not in ["spacing", "radius"] and type in ["u32", "&str"],
       do: "#{String.upcase(id)}_PX"

  defp rust_metric_name(_group, id, _type), do: String.upcase(id)

  # ── Naming ─────────────────────────────────────────────────────────────────

  @spec camel(String.t()) :: String.t()
  defp camel(id) do
    [first | rest] = String.split(id, "_")
    first <> Enum.map_join(rest, &String.capitalize/1)
  end

  @spec pascal(String.t()) :: String.t()
  defp pascal(id), do: id |> String.split("_") |> Enum.map_join(&String.capitalize/1)

  @spec hex(non_neg_integer()) :: String.t()
  defp hex(value), do: value |> Integer.to_string(16) |> String.pad_leading(2, "0")
end
