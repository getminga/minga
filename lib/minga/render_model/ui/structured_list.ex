defmodule Minga.RenderModel.UI.StructuredList do
  @moduledoc "Shared semantic model for resident structured list surfaces (`gui_structured_list`, opcode `0xBB`)."

  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.OutputDrawer

  @type surface_id ::
          :diagnostics
          | :quickfix
          | :output
          | :install_output
          | :snapshot_drawer
          | :observatory
          | :edit_timeline
          | :extension_sidebar
          | :remote_nodes_popover
  @type placement :: :drawer | :sidebar | :strip | :sidebar_right | :popover
  @type chrome_anchor :: :none | :modeline_mcp | :header_nodes | :modeline_nodes
  @type status :: :ready | :loading | :empty | :error | :waiting | :working
  @type control_kind :: :toolbar | :filter | :footer | :row_action
  @type tone :: :none | :accent | :error | :warning | :info | :hint | :success | :muted
  @type glyph ::
          :none
          | :error
          | :warning
          | :info
          | :hint
          | :current_arrow
          | :waiting
          | :working
          | :done
          | :failed
          | :supervisor
          | :buffer
          | :agent_session
          | :lsp
          | :service
          | :worker
          | :git_modified
          | :git_added
          | :git_deleted
          | :git_renamed
          | :git_copied
          | :git_untracked
          | :git_conflicted
          | :debug

  # Surface flags (`docs/protocol_schema.toml`, `gui_structured_list`).
  @flag_requires_focus_for_hit_testing 0x01
  @flag_selection_only_when_focused 0x02
  @flag_show_current_arrow 0x04
  @flag_follow 0x08
  @flag_resizable 0x10
  @flag_contiguous_ids 0x20
  @flag_selectable_text 0x40
  @flag_filters_changed 0x80

  # Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
  @row_title_accent 0x01
  @row_title_truncate_head 0x02
  @row_tinted 0x04
  @row_edge_mark 0x08
  @row_actionable 0x10
  @row_expandable 0x20
  @row_expanded 0x40
  @row_section_header 0x80

  # Control flags (`docs/protocol_schema.toml`, `structured_list_control`).
  @control_active 0x01
  @control_disabled 0x02

  @subsystem_names {"Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"}

  @doc "Row flag highlighting the title in the accent color."
  @spec row_title_accent() :: byte()
  def row_title_accent, do: @row_title_accent

  @doc "Row flag truncating the title from the head instead of the tail."
  @spec row_title_truncate_head() :: byte()
  def row_title_truncate_head, do: @row_title_truncate_head

  @doc "Row flag applying a soft tonal background fill."
  @spec row_tinted() :: byte()
  def row_tinted, do: @row_tinted

  @doc "Row flag rendering a leading semantic edge bar."
  @spec row_edge_mark() :: byte()
  def row_edge_mark, do: @row_edge_mark

  @doc "Row flag marking a row as interactive/actionable."
  @spec row_actionable() :: byte()
  def row_actionable, do: @row_actionable

  @doc "Row flag marking a row or section header as expandable/collapsible."
  @spec row_expandable() :: byte()
  def row_expandable, do: @row_expandable

  @doc "Row flag marking an expandable row or section header as currently expanded."
  @spec row_expanded() :: byte()
  def row_expanded, do: @row_expanded

  @doc "Row flag marking a row as a section or group header."
  @spec row_section_header() :: byte()
  def row_section_header, do: @row_section_header

  @doc "Control flag marking a toolbar or filter control as active."
  @spec control_active() :: byte()
  def control_active, do: @control_active

  @doc "Control flag marking a toolbar or filter control as disabled."
  @spec control_disabled() :: byte()
  def control_disabled, do: @control_disabled

  @doc "Surface flag requiring focus before pointer hit testing."
  @spec flag_requires_focus_for_hit_testing() :: byte()
  def flag_requires_focus_for_hit_testing, do: @flag_requires_focus_for_hit_testing

  @doc "Surface flag showing row selection only while the surface has keyboard focus."
  @spec flag_selection_only_when_focused() :: byte()
  def flag_selection_only_when_focused, do: @flag_selection_only_when_focused

  @doc "Surface flag showing the current-item arrow beside `current_id`."
  @spec flag_show_current_arrow() :: byte()
  def flag_show_current_arrow, do: @flag_show_current_arrow

  @doc "Surface flag indicating the drawer follows newly appended rows."
  @spec flag_follow() :: byte()
  def flag_follow, do: @flag_follow

  @doc "Surface flag enabling the resizable top divider handle."
  @spec flag_resizable() :: byte()
  def flag_resizable, do: @flag_resizable

  @doc "Surface flag requiring strictly contiguous row IDs starting at `first_retained_id`."
  @spec flag_contiguous_ids() :: byte()
  def flag_contiguous_ids, do: @flag_contiguous_ids

  @doc "Surface flag allowing text selection within row contents."
  @spec flag_selectable_text() :: byte()
  def flag_selectable_text, do: @flag_selectable_text

  @doc "Surface flag indicating active filters differ from the preset defaults."
  @spec flag_filters_changed() :: byte()
  def flag_filters_changed, do: @flag_filters_changed

  @doc "Derives a deterministic non-zero u64 instance ID for an extension sidebar."
  @spec extension_sidebar_instance_id(String.t()) :: pos_integer()
  def extension_sidebar_instance_id(sidebar_id) when is_binary(sidebar_id) do
    <<id::unsigned-64, _rest::binary>> =
      :crypto.hash(:sha256, :erlang.term_to_binary({:extension_sidebar, sidebar_id}))

    if id == 0, do: 1, else: id
  end

  defmodule Hint do
    @moduledoc "One header hint pill for a structured list surface."

    @enforce_keys [:key, :label]
    defstruct key: "", label: "", action_id: "", accessibility_label: ""

    @type t :: %__MODULE__{
            key: String.t(),
            label: String.t(),
            action_id: String.t(),
            accessibility_label: String.t()
          }
  end

  defmodule Control do
    @moduledoc "One interactive control on a structured list surface or row."

    @enforce_keys [:kind, :label, :action_id]
    defstruct kind: :toolbar,
              key: "",
              label: "",
              value: "",
              action_id: "",
              accessibility_label: "",
              tone: :none,
              flags: 0

    @type t :: %__MODULE__{
            kind: Minga.RenderModel.UI.StructuredList.control_kind(),
            key: String.t(),
            label: String.t(),
            value: String.t(),
            action_id: String.t(),
            accessibility_label: String.t(),
            tone: Minga.RenderModel.UI.StructuredList.tone(),
            flags: byte()
          }
  end

  defmodule Banner do
    @moduledoc "Optional inline banner displayed above a structured list surface (`id == 0` means absent)."

    @enforce_keys [:id]
    defstruct id: 0, tone: :none, message: "", action_id: "", action_label: ""

    @type t :: %__MODULE__{
            id: non_neg_integer(),
            tone: Minga.RenderModel.UI.StructuredList.tone(),
            message: String.t(),
            action_id: String.t(),
            action_label: String.t()
          }
  end

  defmodule Sample do
    @moduledoc "One sparkline sample value (0..65535) attached to a structured list row."

    @enforce_keys [:value]
    defstruct value: 0

    @type t :: %__MODULE__{value: 0..65_535}
  end

  defmodule Row do
    @moduledoc "One row in a structured list surface, ordered by strictly ascending non-zero id."

    @enforce_keys [:id, :title]
    defstruct id: 0,
              parent_id: 0,
              depth: 0,
              glyph: :none,
              tone: :none,
              flags: 0,
              icon: "",
              title: "",
              subtitle: "",
              badge: "",
              meta: "",
              samples: [],
              actions: []

    @type t :: %__MODULE__{
            id: pos_integer(),
            parent_id: non_neg_integer(),
            depth: byte(),
            glyph: Minga.RenderModel.UI.StructuredList.glyph(),
            tone: Minga.RenderModel.UI.StructuredList.tone(),
            flags: byte(),
            icon: String.t(),
            title: String.t(),
            subtitle: String.t(),
            badge: String.t(),
            meta: String.t(),
            samples: [Sample.t()],
            actions: [Control.t()]
          }
  end

  @type output_source :: %{
          rows: OutputDrawer.rows(),
          filter: OutputDrawer.filter(),
          filter_key: tuple(),
          first_retained_id: non_neg_integer(),
          last_id: non_neg_integer()
        }

  @type install_output_source :: %{
          first_id: non_neg_integer(),
          count: non_neg_integer(),
          lines: :queue.queue(String.t())
        }

  @typedoc """
  Either already-projected rows or a resident source carried without per-frame struct allocation.

  The encoder materializes resident sources only when emitting `replace_rows = 1` or `replace_rows = 2`.
  """
  @type rows_source ::
          [Row.t()]
          | {:diagnostics, tuple()}
          | {:quickfix, tuple()}
          | {:output, output_source()}
          | {:install_output, install_output_source()}

  @enforce_keys [:surface_id]
  defstruct surface_id: :diagnostics,
            instance_id: 0,
            placement: :drawer,
            offer: 0,
            focused?: false,
            flags: 0,
            status: :ready,
            status_label: "",
            height_percent: 0,
            selected_id: 0,
            current_id: 0,
            marked_id: 0,
            anchor_id: 0,
            resume_generation: 0,
            scroll_sequence: 0,
            title: "",
            subtitle: "",
            footer_caption: "",
            hints: [],
            controls: [],
            banner: nil,
            empty: nil,
            first_retained_id: 0,
            rows: [],
            chrome_anchor: :none,
            dep_key: nil,
            native_binding: nil

  @type t :: %__MODULE__{
          surface_id: surface_id(),
          instance_id: non_neg_integer(),
          placement: placement(),
          offer: non_neg_integer(),
          focused?: boolean(),
          flags: byte(),
          status: status(),
          status_label: String.t(),
          height_percent: byte(),
          selected_id: non_neg_integer(),
          current_id: non_neg_integer(),
          marked_id: non_neg_integer(),
          anchor_id: non_neg_integer(),
          resume_generation: non_neg_integer(),
          scroll_sequence: non_neg_integer(),
          title: String.t(),
          subtitle: String.t(),
          footer_caption: String.t(),
          hints: [Hint.t()],
          controls: [Control.t()],
          banner: Banner.t() | nil,
          empty: EmptyList.t() | nil,
          first_retained_id: non_neg_integer(),
          rows: rows_source(),
          chrome_anchor: chrome_anchor(),
          dep_key: term(),
          native_binding: term()
        }

  @doc "Returns the hidden model for `surface_id`."
  @spec hidden(surface_id(), placement(), non_neg_integer()) :: t()
  def hidden(surface_id, placement \\ :drawer, instance_id \\ 0) do
    %__MODULE__{surface_id: surface_id, placement: placement, instance_id: instance_id}
  end

  @doc "Returns the number of rows without allocating row structs for resident tuple sources."
  @spec row_count(t()) :: non_neg_integer()
  def row_count(%__MODULE__{rows: rows}) when is_list(rows), do: length(rows)
  def row_count(%__MODULE__{rows: {:diagnostics, entries}}), do: tuple_size(entries)
  def row_count(%__MODULE__{rows: {:quickfix, entries}}), do: tuple_size(entries)
  def row_count(%__MODULE__{rows: {:install_output, %{count: count}}}), do: count

  def row_count(%__MODULE__{rows: {:output, source}}) do
    length(output_rows_since(source, 0))
  end

  @doc "Materializes the surface's rows as `%Row{}` structs."
  @spec rows(t()) :: [Row.t()]
  def rows(%__MODULE__{rows: rows}) when is_list(rows), do: rows

  def rows(%__MODULE__{rows: {:diagnostics, entries}}) do
    diagnostic_rows(entries, tuple_size(entries) - 1, [])
  end

  def rows(%__MODULE__{rows: {:quickfix, entries}}) do
    flags = Bitwise.bor(@row_title_accent, @row_title_truncate_head)

    entries
    |> Tuple.to_list()
    |> Enum.with_index(1)
    |> Enum.map(fn {{location, text}, id} ->
      %Row{
        id: id,
        glyph: :none,
        tone: :accent,
        flags: flags,
        title: location,
        subtitle: text,
        badge: "",
        meta: ""
      }
    end)
  end

  def rows(%__MODULE__{rows: {:output, source}}), do: output_rows_since(source, 0)

  def rows(%__MODULE__{rows: {:install_output, source}}),
    do: install_output_rows_from(source, source.first_id)

  @doc "Materializes matching output rows strictly after `since_id`, oldest first."
  @spec output_rows_since(output_source(), non_neg_integer()) :: [Row.t()]
  def output_rows_since(%{rows: rows, filter: filter}, since_id) do
    iterator = :gb_trees.iterator_from(since_id + 1, rows)
    collect_output_rows(:gb_trees.next(iterator), filter, [])
  end

  @doc "Materializes retained install output lines starting at `from`, in ascending id order."
  @spec install_output_rows_from(install_output_source(), non_neg_integer()) :: [Row.t()]
  def install_output_rows_from(%{count: 0}, _from), do: []

  def install_output_rows_from(%{first_id: first, count: count, lines: queue}, from) do
    start = max(from, first)
    skip = start - first

    if skip >= count do
      []
    else
      {_sent, remaining} = :queue.split(skip, queue)

      remaining
      |> :queue.to_list()
      |> Enum.with_index(start)
      |> Enum.map(fn {text, id} ->
        %Row{id: id, title: text}
      end)
    end
  end

  @doc "Projects a single `OutputDrawer` row map into a `%Row{}` struct."
  @spec project_output_row(OutputDrawer.row()) :: Row.t()
  def project_output_row(raw) do
    {title, subtitle} = split_output_text(raw.text)
    glyph = output_glyph(raw.level)
    tone = output_tone(raw.level)

    base_flags =
      if raw.level in [2, 3],
        do: Bitwise.bor(@row_tinted, @row_edge_mark),
        else: 0

    flags =
      if raw.has_source,
        do: Bitwise.bor(base_flags, @row_actionable),
        else: base_flags

    %Row{
      id: raw.id,
      glyph: glyph,
      tone: tone,
      flags: flags,
      title: title,
      subtitle: subtitle,
      badge: output_subsystem_label(raw.subsystem),
      meta: format_output_time(raw.ts_secs)
    }
  end

  @spec collect_output_rows(:none | {pos_integer(), OutputDrawer.row(), term()}, term(), [Row.t()]) ::
          [Row.t()]
  defp collect_output_rows(:none, _filter, acc), do: Enum.reverse(acc)

  defp collect_output_rows({_id, raw, iterator}, filter, acc) do
    acc =
      if OutputDrawer.matches?(raw, filter),
        do: [project_output_row(raw) | acc],
        else: acc

    collect_output_rows(:gb_trees.next(iterator), filter, acc)
  end

  @spec split_output_text(String.t()) :: {String.t(), String.t()}
  defp split_output_text(text) do
    case :binary.split(text, "\n") do
      [single] ->
        {String.trim_trailing(single, "\r"), ""}

      [first, rest] ->
        trimmed = String.trim(rest, "\n")
        subtitle = if String.trim(trimmed) == "", do: "", else: trimmed
        {String.trim_trailing(first, "\r"), subtitle}
    end
  end

  @spec output_glyph(non_neg_integer()) :: glyph()
  defp output_glyph(0), do: :debug
  defp output_glyph(1), do: :info
  defp output_glyph(2), do: :warning
  defp output_glyph(3), do: :error
  defp output_glyph(_), do: :none

  @spec output_tone(non_neg_integer()) :: tone()
  defp output_tone(2), do: :warning
  defp output_tone(3), do: :error
  defp output_tone(_), do: :none

  @spec output_subsystem_label(non_neg_integer()) :: String.t()
  defp output_subsystem_label(index) when index >= 0 and index < tuple_size(@subsystem_names),
    do: elem(@subsystem_names, index)

  defp output_subsystem_label(_), do: ""

  @spec format_output_time(non_neg_integer()) :: String.t()
  defp format_output_time(secs) do
    h = div(secs, 3600)
    m = rem(div(secs, 60), 60)
    s = rem(secs, 60)
    "#{two_digits(h)}:#{two_digits(m)}:#{two_digits(s)}"
  end

  @spec two_digits(non_neg_integer()) :: String.t()
  defp two_digits(n) when n < 10, do: "0#{n}"
  defp two_digits(n), do: Integer.to_string(n)

  @spec diagnostic_rows(tuple(), integer(), [Row.t()]) :: [Row.t()]
  defp diagnostic_rows(_entries, -1, acc), do: acc

  defp diagnostic_rows(entries, index, acc) do
    {id, {line, col}, severity, message, producer} = elem(entries, index)

    flags =
      if severity in [:error, :warning] do
        Bitwise.bor(@row_tinted, @row_edge_mark)
      else
        0
      end

    row = %Row{
      id: id,
      glyph: severity,
      tone: severity,
      flags: flags,
      title: message,
      subtitle: "",
      badge: producer || "",
      meta: "#{line + 1}:#{col + 1}"
    }

    diagnostic_rows(entries, index - 1, [row | acc])
  end
end
