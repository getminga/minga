defmodule MingaEditor.LayoutPreset do
  @moduledoc """
  Places a named conversation without rebuilding the source tree.

  A conversation opens beside the ordinary pane it was launched from. When that pane shows no file (the project home's empty window), the conversation takes the pane's place and fills it instead. The pane comes back, under the same id, when the conversation closes or when a file is opened from it, in which case it shows the file on the conversation's left.
  """

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @doc "Mounts the conversation beside the active ordinary pane, or the first one."
  @spec apply(EditorState.t(), :agent_right, String.t()) :: EditorState.t()
  def apply(state, :agent_right, conversation_id) when is_binary(conversation_id) do
    windows = state.workspace.windows

    launching =
      case Windows.active_struct(windows) do
        %Window{id: id} = window ->
          if Windows.ordinary?(window), do: id, else: Windows.first_ordinary(windows)

        nil ->
          nil
      end

    if launching do
      {id, windows} = Windows.allocate_id(windows)
      viewport = state.frontend.terminal_viewport
      window = Window.new_agent_chat(id, conversation_id, viewport, launching)

      case WindowTree.split(windows.tree, launching, :vertical, id) do
        {:ok, tree} ->
          windows = windows |> Windows.set_tree(tree) |> Windows.add_window(window)
          put_windows(state, windows)

        :error ->
          state
      end
    else
      state
    end
  end

  @doc """
  Lets a newly mounted conversation take its launching pane's place when that pane shows no file.

  Call it after focus has moved to the conversation. The conversation then fills the space the empty pane had. It keeps the pane's id as its launcher, so the pane it gives back later, on close or for a file, is the same window it replaced.
  """
  @spec fill_empty_launcher(EditorState.t(), Window.id()) :: EditorState.t()
  def fill_empty_launcher(state, conversation_window) do
    %Windows{active: active} = windows = state.workspace.windows

    with {:ok, %Window{content: {:agent_chat, _id}, launched_from: launcher}} <-
           Windows.fetch(windows, conversation_window),
         {:ok, %Window{content: {:empty, :semantic}}} when launcher != active <-
           Windows.fetch(windows, launcher),
         {:ok, windows} <- Windows.remove_window(windows, launcher) do
      put_windows(state, windows)
    else
      _keep -> state
    end
  end

  @doc """
  Mounts an empty pane on the left of a conversation that has no ordinary pane to return to, and makes it the conversation's launcher.

  The pane reuses the id of the empty pane the conversation replaced, so closing the conversation returns focus to the window it was opened from. A file opened from a conversation that fills the window shows in this pane, beside the conversation. Returns `:error` while any ordinary pane exists, because that pane is where the file goes.
  """
  @spec mount_source(EditorState.t(), Window.id()) :: {:ok, EditorState.t(), Window.id()} | :error
  def mount_source(state, conversation_window) do
    windows = state.workspace.windows

    with nil <- Windows.first_ordinary(windows),
         {:ok, %Window{content: {:agent_chat, _id}} = conversation} <-
           Windows.fetch(windows, conversation_window),
         {source, windows} = source_id(windows, conversation.launched_from),
         {:ok, tree} <-
           WindowTree.split(windows.tree, conversation_window, :vertical, source, :before) do
      viewport = state.frontend.terminal_viewport
      pane = Window.new_empty_state(source, viewport.rows, viewport.cols)

      windows =
        windows
        |> Windows.set_tree(tree)
        |> Windows.add_window(pane)
        |> Windows.replace_window(
          conversation_window,
          Window.set_launched_from(conversation, source)
        )

      {:ok, put_windows(state, windows), source}
    else
      _unavailable -> :error
    end
  end

  # The pane a conversation replaced comes back under its own id; any other conversation gets a new one.
  @spec source_id(Windows.t(), Window.id() | nil) :: {Window.id(), Windows.t()}
  defp source_id(%Windows{map: map} = windows, launcher)
       when is_integer(launcher) and not is_map_key(map, launcher),
       do: {launcher, windows}

  defp source_id(windows, _launcher), do: Windows.allocate_id(windows)

  @spec put_windows(EditorState.t(), Windows.t()) :: EditorState.t()
  defp put_windows(state, windows),
    do: %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
end
