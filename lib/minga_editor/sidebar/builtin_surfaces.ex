defmodule MingaEditor.Sidebar.BuiltinSurfaces do
  @moduledoc """
  Projects Editor-owned built-in features into sidebar metadata and picker actions.
  """

  alias MingaEditor.Commands
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Layout
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Session.State
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState

  @builtin_source :builtin
  @observatory_id "observatory"
  @sessions_id "sessions"

  @doc "Returns built-in sidebar entries derived from the Editor’s feature state."
  @spec all(EditorState.t()) :: [Sidebar.entry()]
  def all(state), do: Enum.map(["file_tree", @sessions_id, @observatory_id], &get(state, &1))

  @doc "Projects the requested built-in sidebar, including hidden picker entries."
  @spec get(EditorState.t(), String.t()) :: Sidebar.entry()
  def get(state, "file_tree"), do: MingaEditor.FileTree.Feature.sidebar(state.workspace.file_tree)

  def get(state, @sessions_id) do
    sidebar = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.state(state)

    %Sidebar.Entry{
      source: @builtin_source,
      id: @sessions_id,
      display_name: "Sessions",
      description: "Agent sessions",
      priority: 20,
      preferred_width: 36,
      visible?: sidebar.visible?,
      focused?: sidebar.focused?,
      semantic_kind: "structured_list",
      icon: "folder",
      input_handler: MingaEditor.Input.SessionsSidebar,
      action_handler: {__MODULE__, :handle_sessions_action}
    }
  end

  def get(state, @observatory_id) do
    visible? = SidebarWorkflow.observatory_visible?(state)

    %Sidebar.Entry{
      source: @builtin_source,
      id: @observatory_id,
      display_name: "BEAM Observatory",
      description: "Runtime process tree",
      priority: 30,
      preferred_width: 52,
      visible?: visible?,
      focused?: visible? and SidebarWorkflow.active_id(state) == @observatory_id,
      semantic_kind: "observatory",
      icon: "network",
      offer: 0,
      action_handler: {__MODULE__, :handle_observatory_action}
    }
  end

  @doc "Handles native sidebar actions for the Sessions surface."
  @spec handle_sessions_action(EditorState.t(), String.t(), map()) :: EditorState.t()
  def handle_sessions_action(%EditorState{} = state, "toggle", _context),
    do: KeyDispatch.dispatch_command(state, :agent_tasks)

  def handle_sessions_action(%EditorState{} = state, "activate", _context),
    do: KeyDispatch.dispatch_command(state, :agent_session_history)

  def handle_sessions_action(%EditorState{} = state, _action, _context), do: state

  @doc "Handles native sidebar actions for the BEAM Observatory surface."
  @spec handle_observatory_action(EditorState.t(), String.t(), map()) :: EditorState.t()
  def handle_observatory_action(%EditorState{} = state, "toggle", _context) do
    state
    |> Commands.execute(:toggle_beam_observatory)
    |> normalize_command_result()
  end

  def handle_observatory_action(%EditorState{} = state, "activate", _context) do
    if SidebarWorkflow.observatory_visible?(state) do
      focus_observatory(state)
    else
      state
      |> Commands.execute(:toggle_beam_observatory)
      |> normalize_command_result()
    end
  end

  def handle_observatory_action(%EditorState{} = state, _action, _context), do: state

  @spec focus_observatory(EditorState.t()) :: EditorState.t()
  defp focus_observatory(state) do
    was_active? = SidebarWorkflow.active_id(state) == @observatory_id
    file_tree_focused? = FileTreeState.focused?(state.workspace.file_tree)
    file_tree = FileTreeState.unfocus(state.workspace.file_tree)
    workspace = State.set_file_tree(state.workspace, file_tree)
    state = %{state | workspace: State.set_keymap_scope(workspace, :editor)}

    state =
      if was_active? and file_tree_focused? do
        SidebarWorkflow.refresh_observatory_offer(state)
      else
        state
      end

    state
    |> SidebarWorkflow.select(@observatory_id)
    |> Layout.invalidate()
  end

  @spec normalize_command_result(EditorState.t() | {EditorState.t(), term()}) :: EditorState.t()
  defp normalize_command_result({state, _effect}), do: state
  defp normalize_command_result(state), do: state
end
