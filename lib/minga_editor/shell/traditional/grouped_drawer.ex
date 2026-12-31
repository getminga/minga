defmodule MingaEditor.Shell.Traditional.GroupedDrawer do
  @moduledoc """
  Shared selection, filtering, offer-token, and traditional-shell state helpers for grouped `StructuredList` bottom drawers (`ExtensionsDrawer`, `ToolsDrawer`, and `McpSetupDrawer`).
  """

  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @doc "Moves a drawer's selection one row forward or backward, returning `drawer` unchanged when empty."
  @spec move(map(), :next | :previous) :: map()
  def move(%{rows: []} = drawer, _direction), do: drawer

  def move(%{rows: rows, selected: selected} = drawer, direction),
    do: %{drawer | selected: move_selection(rows, selected, direction)}

  @doc "Moves `selected` one entry forward or backward within `rows`, clamping to list bounds."
  @spec move_selection([map()], term(), :next | :previous) :: term()
  def move_selection([], _selected, _direction), do: nil

  def move_selection(rows, selected, direction) do
    last = length(rows) - 1
    current = Enum.find_index(rows, &(&1.name == selected)) || 0

    next_index =
      case direction do
        :next -> min(current + 1, last)
        :previous -> max(current - 1, 0)
      end

    case Enum.at(rows, next_index) do
      %{name: name} -> name
      nil -> nil
    end
  end

  @doc "Selects the visible row in `drawer` matching `row_id`, leaving `drawer` unchanged if missing."
  @spec select_id(map(), pos_integer()) :: map()
  def select_id(%{rows: rows} = drawer, row_id) when is_integer(row_id) do
    case Enum.find(rows, &(&1.id == row_id)) do
      %{name: name} -> %{drawer | selected: name}
      nil -> drawer
    end
  end

  @doc "Returns the currently selected visible row entry, falling back to the first row."
  @spec selected_entry([map()], term()) :: map() | nil
  def selected_entry(rows, selected) do
    Enum.find(rows, &(&1.name == selected)) || List.first(rows)
  end

  @doc "Preserves `selected` when still present in `rows`, otherwise selects the first row."
  @spec keep_selection([map()], term()) :: term()
  def keep_selection([], _selected), do: nil

  def keep_selection(rows, selected) do
    if Enum.any?(rows, &(&1.name == selected)) do
      selected
    else
      hd(rows).name
    end
  end

  @doc "Assigns strictly ascending even wire IDs, reserving odd slots (`id - 1`) for section headers."
  @spec assign_wire_ids([map()]) :: [map()]
  def assign_wire_ids(entries) do
    entries
    |> Enum.with_index(1)
    |> Enum.map(fn {entry, idx} -> Map.put(entry, :id, idx * 2) end)
  end

  @doc "Compares logical row identities without considering row labels or selection."
  @spec same_row_targets?(map(), map()) :: boolean()
  def same_row_targets?(%{rows: old}, %{rows: next}), do: same_named_rows?(old, next)

  @spec same_named_rows?([map()], [map()]) :: boolean()
  defp same_named_rows?(rows, rows), do: true

  defp same_named_rows?(
         [%{id: id, name: name, group: group} | old],
         [%{id: id, name: name, group: group} | next]
       ),
       do: same_named_rows?(old, next)

  defp same_named_rows?(_old, _next), do: false

  @doc "Returns true when `actions` includes an entry with the given `action_id`."
  @spec has_action?([{String.t(), String.t()}], String.t()) :: boolean()
  def has_action?(actions, action_id) when is_list(actions) and is_binary(action_id) do
    Enum.any?(actions, fn {_label, id} -> id == action_id end)
  end

  @doc "Updates the query and enters edit mode for input from the native field."
  @spec set_query(
          map(),
          pos_integer(),
          String.t(),
          :native | :keyboard,
          ([map()], atom(), String.t() -> [map()])
        ) :: map()
  def set_query(%{query: query} = drawer, _offer, query, :native, _apply_fn),
    do: set_query_active(drawer, true)

  def set_query(%{query: query} = drawer, _offer, query, :keyboard, _apply_fn), do: drawer

  def set_query(drawer, offer, query, origin, apply_fn)
      when is_integer(offer) and offer > 0 and is_binary(query) do
    rows = apply_fn.(drawer.all_rows, drawer.filter, query)
    selected = keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        query: query,
        query_active?: drawer.query_active? or origin == :native,
        rows: rows,
        selected: selected
    }
  end

  @doc "Changes filter activation without changing the ordinary row offer."
  @spec set_query_active(map(), boolean()) :: map()
  def set_query_active(%{query_active?: active} = drawer, active), do: drawer
  def set_query_active(drawer, active), do: %{drawer | query_active?: active}

  @doc "Clears a drawer's query string and deactivates query focus."
  @spec clear_query(map(), pos_integer(), ([map()], atom(), String.t() -> [map()])) :: map()
  def clear_query(%{query: ""} = drawer, _offer, _fn), do: set_query_active(drawer, false)

  def clear_query(drawer, offer, apply_fn) when is_integer(offer) and offer > 0 do
    rows = apply_fn.(drawer.all_rows, drawer.filter, "")
    selected = keep_selection(rows, drawer.selected)

    %{
      drawer
      | offer: offer,
        query: "",
        query_active?: false,
        rows: rows,
        selected: selected
    }
  end

  @doc "Generates a strictly increasing positive offer token."
  @spec next_offer() :: pos_integer()
  def next_offer, do: System.unique_integer([:positive, :monotonic])

  @doc "The start of a two-key drawer binding the active drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.drawers(shell).prefix

  def awaited_key(%EditorState{}), do: nil

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix),
    do: update_traditional_state(state, &TraditionalState.await_drawer_key(&1, prefix))

  @doc "Applies `fun` to the active traditional shell state when present."
  @spec update_traditional_state(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  def update_traditional_state(%EditorState{shell_runtime: runtime} = state, fun) do
    case Runtime.state(runtime) do
      %TraditionalState{} = shell ->
        %{state | shell_runtime: Runtime.install_traditional_state(runtime, fun.(shell))}

      _other ->
        state
    end
  end
end
