defmodule MingaEditor.Input.Sidebar do
  @moduledoc """
  Generic input handler for sidebars that do not provide a specialized input handler.

  The focus tree routes mouse events with the sidebar id in the node ref. A
  declared key uses its captured binding and the same acknowledged action offers
  as the native controls; there is no raw extension key callback.
  """

  @behaviour MingaEditor.Input.Handler

  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusTree.Node
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    key = {codepoint, modifiers}
    ExtensionShortcuts.handle_admitted_key(state, key, ExtensionShortcuts.capture_key(state, key))
  end

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, _text) do
    case active_sidebar(state) do
      nil -> {:passthrough, state}
      _sidebar -> {:handled, state}
    end
  end

  @impl true
  @spec handle_mouse_at_node(
          EditorState.t(),
          Node.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()
  def handle_mouse_at_node(
        state,
        %Node{ref: sidebar_id, rect: {top, left, _width, _height}, target_version: revision},
        row,
        col,
        button,
        mods,
        event_type,
        click_count
      )
      when is_binary(sidebar_id) do
    context = %{
      row: row - top,
      col: col - left,
      button: button,
      modifiers: mods,
      event_type: event_type,
      click_count: click_count
    }

    state =
      if button == :left and event_type == :press,
        do: Sidebar.pointer_focus(state, sidebar_id),
        else: state

    {:handled, dispatch_mouse(state, sidebar_id, revision, context)}
  end

  def handle_mouse_at_node(state, _node, _row, _col, _button, _mods, _event_type, _click_count) do
    {:passthrough, state}
  end

  @spec dispatch_mouse(EditorState.t(), String.t(), reference() | nil, map()) :: EditorState.t()
  defp dispatch_mouse(state, id, revision, context) when is_reference(revision) do
    with %{id: ^id, revision: ^revision} <- Sidebar.active_in_editor(state),
         %{value: %{revision: ^revision}} = slot <- state.extension_surfaces.sidebar_view.slot do
      Sidebar.dispatch_bound_action(state, slot, "mouse", context)
    else
      _stale -> state
    end
  end

  defp dispatch_mouse(state, id, _revision, context),
    do: Sidebar.dispatch_action(Sidebar.table_for(state), state, id, "mouse", context)

  @spec active_sidebar(EditorState.t()) :: Sidebar.entry() | nil
  defp active_sidebar(state) do
    state
    |> Sidebar.active_in_editor()
    |> focused_sidebar()
  end

  @spec focused_sidebar(Sidebar.entry() | nil) :: Sidebar.entry() | nil
  defp focused_sidebar(%{focused?: true} = sidebar), do: sidebar
  defp focused_sidebar(_sidebar), do: nil
end
