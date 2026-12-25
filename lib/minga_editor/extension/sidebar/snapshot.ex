defmodule MingaEditor.Extension.Sidebar.Snapshot do
  @moduledoc """
  Cached semantic sidebar content published by an extension.

  Extensions update snapshots when their own state changes. Layout, TUI rendering, and GUI emit code read these values directly from the sidebar registry, so frame rendering never calls arbitrary extension callbacks.
  """

  alias Minga.RenderModel.UI.StructuredList.Control

  @typedoc "Semantic row rendered by generic sidebar surfaces."
  @type row :: %{
          optional(:id) => String.t(),
          optional(:text) => String.t(),
          optional(:subtitle) => String.t() | nil,
          optional(:meta) => String.t() | nil,
          optional(:icon) => String.t() | nil,
          optional(:indent) => non_neg_integer(),
          optional(:selected?) => boolean(),
          optional(:active?) => boolean(),
          optional(:section_header?) => boolean(),
          optional(:actions) => [Control.t()],
          optional(:badge) => String.t() | nil,
          optional(:git_status) => atom() | String.t() | nil,
          optional(:diagnostic_count) => non_neg_integer()
        }

  @typedoc "Sidebar loading/error state."
  @type status :: :ready | :loading | :error | :empty

  @typedoc "Cached snapshot state."
  @type t :: %__MODULE__{
          rows: [row()],
          controls: [Control.t()],
          status: status(),
          message: String.t() | nil,
          structural_fingerprint: non_neg_integer(),
          selection_fingerprint: non_neg_integer(),
          selected_id: String.t() | nil,
          active_id: String.t() | nil
        }

  @enforce_keys [:rows, :structural_fingerprint, :selection_fingerprint]
  defstruct rows: [],
            controls: [],
            status: :ready,
            message: nil,
            structural_fingerprint: 0,
            selection_fingerprint: 0,
            selected_id: nil,
            active_id: nil

  @control_active 0x01
  @control_disabled 0x02

  @doc "Builds a sidebar toolbar or row-action control from keyword or map attributes."
  @spec control(keyword() | map()) :: Control.t()
  def control(attrs), do: normalize_control(attrs, :toolbar)

  @doc "Builds a snapshot and always derives structural and selection fingerprints from the normalized content."
  @spec new(keyword() | map()) :: t()
  def new(attrs \\ []) do
    attrs = Map.new(attrs)
    rows = attrs |> Map.get(:rows, []) |> normalize_rows()
    controls = attrs |> Map.get(:controls, []) |> normalize_controls(:toolbar)
    selected_id = Map.get(attrs, :selected_id) || selected_row_id(rows)
    active_id = Map.get(attrs, :active_id)
    status = Map.get(attrs, :status, :ready)
    message = Map.get(attrs, :message)

    structural_fp = structural_fingerprint(rows, status, message, controls)
    selection_fp = selection_fingerprint(rows, selected_id, active_id)

    %__MODULE__{
      rows: rows,
      controls: controls,
      status: status,
      message: message,
      structural_fingerprint: structural_fp,
      selection_fingerprint: selection_fp,
      selected_id: selected_id,
      active_id: active_id
    }
  end

  @doc "Returns true when two snapshots have identical normalized structure (guards against fingerprint collisions)."
  @spec same_structure?(t(), t()) :: boolean()
  def same_structure?(%__MODULE__{} = a, %__MODULE__{} = b) do
    a.structural_fingerprint == b.structural_fingerprint and
      a.status == b.status and
      a.message == b.message and
      a.controls == b.controls and
      Enum.map(a.rows, &structural_row/1) == Enum.map(b.rows, &structural_row/1)
  end

  @doc "Returns true when two snapshots differ only by selection/focus state."
  @spec selection_only_change?(t(), t()) :: boolean()
  def selection_only_change?(%__MODULE__{} = old, %__MODULE__{} = new) do
    same_structure?(old, new) and old.selection_fingerprint != new.selection_fingerprint
  end

  @spec structural_fingerprint([row()], status(), String.t() | nil, [Control.t()]) ::
          non_neg_integer()
  defp structural_fingerprint(rows, status, message, controls) do
    rows
    |> Enum.map(&structural_row/1)
    |> then(&:erlang.phash2({status, message, controls, &1}))
  end

  @spec selection_fingerprint([row()], String.t() | nil, String.t() | nil) :: non_neg_integer()
  defp selection_fingerprint(rows, selected_id, active_id) do
    selected_rows =
      Enum.map(rows, fn row -> {Map.get(row, :id), Map.get(row, :selected?, false)} end)

    active_rows = Enum.map(rows, fn row -> {Map.get(row, :id), Map.get(row, :active?, false)} end)
    :erlang.phash2({selected_id, active_id, selected_rows, active_rows})
  end

  @spec structural_row(row()) :: tuple()
  defp structural_row(row) do
    {
      Map.get(row, :id),
      Map.get(row, :text, ""),
      optional_string(row, :subtitle),
      optional_string(row, :meta),
      Map.get(row, :icon),
      Map.get(row, :indent, 0),
      Map.get(row, :section_header?, false),
      Map.get(row, :actions, []),
      Map.get(row, :badge),
      Map.get(row, :git_status),
      Map.get(row, :diagnostic_count, 0)
    }
  end

  @spec optional_string(row(), atom()) :: String.t()
  defp optional_string(row, key) do
    case Map.get(row, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  @spec normalize_rows([row()]) :: [row()]
  defp normalize_rows(rows) when is_list(rows) do
    Enum.map(rows, fn row ->
      case Map.get(row, :actions) do
        actions when is_list(actions) ->
          Map.put(row, :actions, normalize_controls(actions, :row_action))

        _ ->
          row
      end
    end)
  end

  defp normalize_rows(_rows), do: []

  @spec normalize_controls(
          [Control.t() | keyword() | map()],
          Minga.RenderModel.UI.StructuredList.control_kind() | atom()
        ) :: [Control.t()]
  defp normalize_controls(controls, default_kind) when is_list(controls) do
    Enum.map(controls, &normalize_control(&1, default_kind))
  end

  defp normalize_controls(_controls, _default_kind), do: []

  @spec normalize_control(Control.t() | keyword() | map(), atom()) :: Control.t()
  defp normalize_control(%Control{} = control, _default_kind), do: control

  defp normalize_control(attrs, default_kind) do
    attrs = Map.new(attrs)
    base_flags = Map.get(attrs, :flags, 0)

    flags =
      base_flags
      |> set_flag(@control_active, Map.get(attrs, :active?, false))
      |> set_flag(@control_disabled, Map.get(attrs, :disabled?, false))

    %Control{
      kind: Map.get(attrs, :kind, default_kind),
      key: Map.get(attrs, :key, ""),
      label: Map.get(attrs, :label, ""),
      value: Map.get(attrs, :value, ""),
      action_id: Map.get(attrs, :action_id, ""),
      accessibility_label: Map.get(attrs, :accessibility_label, ""),
      tone: Map.get(attrs, :tone, :none),
      flags: flags
    }
  end

  @spec set_flag(byte(), byte(), boolean()) :: byte()
  defp set_flag(flags, bit, true), do: Bitwise.bor(flags, bit)
  defp set_flag(flags, _bit, _false), do: flags

  @spec selected_row_id([row()]) :: String.t() | nil
  defp selected_row_id(rows) do
    rows
    |> Enum.find(&Map.get(&1, :selected?, false))
    |> case do
      nil -> nil
      row -> Map.get(row, :id)
    end
  end
end
