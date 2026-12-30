defmodule MingaEditor.Extension.Sidebar.Snapshot do
  @moduledoc """
  Cached semantic sidebar content published by an extension.

  Extensions update snapshots when their own state changes. Layout, TUI rendering, and GUI emit code read these values directly from the sidebar registry, so frame rendering never calls arbitrary extension callbacks.
  """

  alias Minga.Extension.PublicationValidation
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

  @max_rows 4_096
  @max_controls 255
  @max_title 65_529
  @tones [:none, :accent, :error, :warning, :info, :hint, :success, :muted]
  @git_statuses [:modified, :added, :deleted, :renamed, :copied, :untracked, :conflicted]

  @doc "Builds a sidebar toolbar or row-action control from keyword or map attributes."
  @spec control(keyword() | map()) :: Control.t()
  def control(attrs) do
    case normalize_control(attrs, :toolbar) do
      {:ok, control} -> control
      {:error, reason} -> raise ArgumentError, "invalid sidebar control: #{inspect(reason)}"
    end
  end

  @doc "Builds a snapshot and always derives structural and selection fingerprints from normalized content."
  @spec new(keyword() | map()) :: t()
  def new(attrs \\ []) do
    case cast(attrs) do
      {:ok, snapshot} -> snapshot
      {:error, reason} -> raise ArgumentError, "invalid sidebar snapshot: #{inspect(reason)}"
    end
  end

  @doc "Validates an SDK snapshot before it can change a publication."
  @spec cast(term()) :: {:ok, t()} | {:error, term()}
  def cast(%__MODULE__{rows: _, structural_fingerprint: _, selection_fingerprint: _} = snapshot),
    do: cast(Map.from_struct(snapshot))

  def cast(%{__struct__: __MODULE__}), do: {:error, {:invalid, :snapshot}}

  def cast(attrs) do
    with {:ok, attrs} <- attributes(attrs, :snapshot),
         :ok <- PublicationValidation.data(attrs),
         {:ok, rows} <- collect(Map.get(attrs, :rows, []), @max_rows, :rows, &normalize_row/1),
         {:ok, controls} <- normalize_controls(Map.get(attrs, :controls, []), :toolbar),
         :ok <-
           fields(attrs,
             status: &(&1 in [:ready, :loading, :error, :empty]),
             message: &optional_text?/1,
             selected_id: &optional_id?/1,
             active_id: &optional_id?/1
           ) do
      selected_id = Map.get(attrs, :selected_id) || flagged_id(rows, :selected?)
      active_id = Map.get(attrs, :active_id)
      status = Map.get(attrs, :status, :ready)
      message = Map.get(attrs, :message)

      {:ok,
       %__MODULE__{
         rows: rows,
         controls: controls,
         status: status,
         message: message,
         structural_fingerprint: structural_fingerprint(rows, status, message, controls),
         selection_fingerprint: selection_fingerprint(rows, selected_id, active_id),
         selected_id: selected_id,
         active_id: active_id
       }}
    end
  end

  @spec flagged_id([row()], atom()) :: String.t() | nil
  defp flagged_id(rows, flag) do
    case Enum.filter(rows, &Map.get(&1, flag, false)) do
      [%{id: id}] -> id
      _no_unique_selection -> nil
    end
  end

  @doc "Converts plain map or keyword attributes to a map, or reports the invalid field."
  @spec attributes(term(), atom()) :: {:ok, map()} | {:error, term()}
  def attributes(attrs, _field) when is_map(attrs) and not is_struct(attrs), do: {:ok, attrs}

  def attributes(attrs, field) when is_list(attrs) do
    if Keyword.keyword?(attrs), do: {:ok, Map.new(attrs)}, else: {:error, {:invalid, field}}
  end

  def attributes(_attrs, field), do: {:error, {:invalid, field}}

  @doc "Validates present fields in order and reports the first invalid field."
  @spec fields(map(), [{atom(), (term() -> boolean())}]) :: :ok | {:error, term()}
  def fields(attrs, validators) do
    Enum.reduce_while(validators, :ok, fn {field, valid?}, :ok ->
      validate_field(Map.fetch(attrs, field), field, valid?)
    end)
  end

  @spec validate_field({:ok, term()} | :error, atom(), (term() -> boolean())) ::
          {:cont, :ok} | {:halt, {:error, {:invalid, atom()}}}
  defp validate_field(:error, _field, _valid?), do: {:cont, :ok}

  defp validate_field({:ok, value}, field, valid?) do
    if valid?.(value), do: {:cont, :ok}, else: {:halt, {:error, {:invalid, field}}}
  end

  @doc "Checks whether a nonempty title fits the sidebar title's wire limit."
  @spec title?(term()) :: boolean()
  def title?(value), do: value != "" and PublicationValidation.text?(value, @max_title)

  @spec optional_text?(term()) :: boolean()
  defp optional_text?(value), do: is_nil(value) or PublicationValidation.text?(value)

  @spec optional_id?(term()) :: boolean()
  defp optional_id?(value), do: is_nil(value) or PublicationValidation.id?(value)

  @doc "Returns true when two snapshots have identical normalized structure (guards against fingerprint collisions)."
  @spec same_structure?(t(), t()) :: boolean()
  def same_structure?(%__MODULE__{} = a, %__MODULE__{} = b) do
    a.structural_fingerprint == b.structural_fingerprint and
      a.status == b.status and
      a.message == b.message and
      a.controls == b.controls and
      same_rows?(a, b)
  end

  @doc "Compares normalized row content independently of selection and focus."
  @spec same_rows?(t(), t()) :: boolean()
  def same_rows?(%__MODULE__{} = a, %__MODULE__{} = b),
    do: Enum.map(a.rows, &structural_row/1) == Enum.map(b.rows, &structural_row/1)

  @doc "Returns the snapshot-local positions of the selected and current rows."
  @spec selection(t()) :: {non_neg_integer(), non_neg_integer()}
  def selection(%__MODULE__{} = snapshot) do
    indexed = Enum.with_index(snapshot.rows, 1)

    {position(indexed, snapshot.selected_id, :selected?),
     position(indexed, snapshot.active_id, :active?)}
  end

  @spec position([{row(), pos_integer()}], String.t() | nil, atom()) :: non_neg_integer()
  defp position(indexed, logical_id, flag) do
    rows = Enum.reject(indexed, fn {row, _position} -> Map.get(row, :section_header?, false) end)

    matching =
      if logical_id,
        do: Enum.filter(rows, fn {row, _position} -> Map.get(row, :id) == logical_id end),
        else: []

    case matching do
      [{_row, position}] -> position
      _absent_or_ambiguous -> flagged_position(rows, flag)
    end
  end

  @spec flagged_position([{row(), pos_integer()}], atom()) :: non_neg_integer()
  defp flagged_position(rows, flag) do
    case Enum.filter(rows, fn {row, _position} -> Map.get(row, flag, false) end) do
      [{_row, position}] -> position
      _no_unique_selection -> 0
    end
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

  @spec normalize_row(term()) :: {:ok, row()} | {:error, term()}
  defp normalize_row(%{git_status: status} = row)
       when status in [:conflict, "conflict"] and not is_struct(row),
       do: normalize_row(%{row | git_status: :conflicted})

  defp normalize_row(row) when is_map(row) and not is_struct(row) do
    with :ok <-
           fields(row,
             id: &optional_id?/1,
             text: &PublicationValidation.text?/1,
             subtitle: &optional_text?/1,
             meta: &optional_text?/1,
             icon: &(is_nil(&1) or PublicationValidation.text?(&1, 255)),
             indent: &(is_integer(&1) and &1 in 0..255),
             selected?: &is_boolean/1,
             active?: &is_boolean/1,
             section_header?: &is_boolean/1,
             badge: &optional_text?/1,
             git_status: &git_status?/1,
             diagnostic_count: &(is_integer(&1) and &1 in 0..0xFFFFFFFF)
           ),
         {:ok, actions} <- normalize_controls(Map.get(row, :actions, []), :row_action) do
      {:ok, if(Map.has_key?(row, :actions), do: Map.put(row, :actions, actions), else: row)}
    end
  end

  defp normalize_row(_malformed), do: {:error, {:invalid, :row}}

  @spec git_status?(term()) :: boolean()
  defp git_status?(nil), do: true
  defp git_status?(status) when is_atom(status), do: status in @git_statuses
  defp git_status?(status), do: Enum.any?(@git_statuses, &(Atom.to_string(&1) == status))

  @spec collect(term(), non_neg_integer(), atom(), (term() -> {:ok, item} | {:error, term()})) ::
          {:ok, [item]} | {:error, term()}
        when item: var
  defp collect(items, limit, field, normalize), do: collect(items, limit, field, normalize, [])

  @spec collect(term(), non_neg_integer(), atom(), (term() -> {:ok, item} | {:error, term()}), [
          item
        ]) ::
          {:ok, [item]} | {:error, term()}
        when item: var
  defp collect([], _count, _field, _normalize, acc), do: {:ok, Enum.reverse(acc)}

  defp collect([item | rest], remaining, field, normalize, acc) when remaining > 0 do
    with {:ok, normalized} <- normalize.(item),
         do: collect(rest, remaining - 1, field, normalize, [normalized | acc])
  end

  defp collect(_items, _count, field, _normalize, _acc), do: {:error, {:invalid, field}}

  @spec normalize_controls(term(), :toolbar | :row_action) ::
          {:ok, [Control.t()]} | {:error, term()}
  defp normalize_controls(controls, default_kind) do
    collect(controls, @max_controls, :controls, &normalize_control(&1, default_kind))
  end

  @spec normalize_control(term(), :toolbar | :row_action) :: {:ok, Control.t()} | {:error, term()}
  defp normalize_control(%Control{} = control, default_kind) do
    if PublicationValidation.complete?(control, struct(Control)),
      do: normalize_control(Map.from_struct(control), default_kind),
      else: {:error, {:invalid, :control}}
  end

  defp normalize_control(attrs, default_kind) do
    with {:ok, attrs} <- attributes(attrs, :control),
         :ok <-
           fields(attrs,
             kind: &(&1 in [:toolbar, :filter, :footer, :row_action]),
             key: &PublicationValidation.text?(&1, 255),
             label: &PublicationValidation.text?/1,
             value: &PublicationValidation.text?/1,
             action_id: &PublicationValidation.text?(&1, 255),
             accessibility_label: &PublicationValidation.text?/1,
             tone: &(&1 in @tones),
             flags: &(is_integer(&1) and &1 in 0..3),
             active?: &is_boolean/1,
             disabled?: &is_boolean/1
           ) do
      control = struct(%Control{kind: default_kind, label: "", action_id: ""}, attrs)

      flags =
        control.flags
        |> set_flag(@control_active, Map.get(attrs, :active?, false))
        |> set_flag(@control_disabled, Map.get(attrs, :disabled?, false))

      {:ok, %{control | flags: flags}}
    end
  end

  @spec set_flag(byte(), byte(), boolean()) :: byte()
  defp set_flag(flags, bit, true), do: Bitwise.bor(flags, bit)
  defp set_flag(flags, _bit, false), do: flags
end
