defmodule Minga.RenderModel.UI.StructuredList do
  @moduledoc "Shared semantic model for resident structured list surfaces (`gui_structured_list`, opcode `0xBB`)."

  alias Minga.RenderModel.UI.EmptyList

  @type surface_id :: :diagnostics | :quickfix
  @type placement :: :drawer
  @type tone :: :none | :accent | :error | :warning | :info | :hint
  @type glyph :: :none | :error | :warning | :info | :hint | :current_arrow

  # Row flags (`docs/protocol_schema.toml`, `structured_list_row`).
  @row_title_accent 0x01
  @row_title_truncate_head 0x02
  @row_tinted 0x04
  @row_edge_mark 0x08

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

  defmodule Row do
    @moduledoc "One row in a structured list surface, ordered by strictly ascending non-zero id."

    @enforce_keys [:id, :title]
    defstruct id: 0,
              glyph: :none,
              tone: :none,
              flags: 0,
              title: "",
              subtitle: "",
              badge: "",
              meta: ""

    @type t :: %__MODULE__{
            id: pos_integer(),
            glyph: Minga.RenderModel.UI.StructuredList.glyph(),
            tone: Minga.RenderModel.UI.StructuredList.tone(),
            flags: byte(),
            title: String.t(),
            subtitle: String.t(),
            badge: String.t(),
            meta: String.t()
          }
  end

  @typedoc """
  Either already-projected rows or a resident source tuple carried without per-frame struct allocation.

  The encoder materializes `{:diagnostics, tuple}` and `{:quickfix, tuple}` only when `replace_rows` is set.
  """
  @type rows_source :: [Row.t()] | {:diagnostics, tuple()} | {:quickfix, tuple()}

  @enforce_keys [:surface_id]
  defstruct surface_id: :diagnostics,
            placement: :drawer,
            offer: 0,
            focused?: false,
            flags: 0,
            selected_id: 0,
            current_id: 0,
            title: "",
            hints: [],
            empty: nil,
            rows: []

  @type t :: %__MODULE__{
          surface_id: surface_id(),
          placement: placement(),
          offer: non_neg_integer(),
          focused?: boolean(),
          flags: byte(),
          selected_id: non_neg_integer(),
          current_id: non_neg_integer(),
          title: String.t(),
          hints: [Hint.t()],
          empty: EmptyList.t() | nil,
          rows: rows_source()
        }

  @doc "Returns the hidden model for `surface_id`."
  @spec hidden(surface_id(), placement()) :: t()
  def hidden(surface_id, placement \\ :drawer) do
    %__MODULE__{surface_id: surface_id, placement: placement}
  end

  @doc "Returns the number of rows without allocating row structs for resident tuple sources."
  @spec row_count(t()) :: non_neg_integer()
  def row_count(%__MODULE__{rows: rows}) when is_list(rows), do: length(rows)
  def row_count(%__MODULE__{rows: {:diagnostics, entries}}), do: tuple_size(entries)
  def row_count(%__MODULE__{rows: {:quickfix, entries}}), do: tuple_size(entries)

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
