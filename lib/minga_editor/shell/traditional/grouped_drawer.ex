defmodule MingaEditor.Shell.Traditional.GroupedDrawer do
  @moduledoc """
  Shared selection, offer-token, and traditional-shell state helpers for grouped `StructuredList` bottom drawers (`ExtensionsDrawer` and `ToolsDrawer`).
  """

  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @doc "Moves `selected` one entry forward or backward within `rows`, clamping to list bounds."
  @spec move_selection([map()], atom() | nil, :next | :previous) :: atom() | nil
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
  @spec selected_entry([map()], atom() | nil) :: map() | nil
  def selected_entry(rows, selected) do
    Enum.find(rows, &(&1.name == selected)) || List.first(rows)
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
