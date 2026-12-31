defmodule MingaEditor.Extension.EditorAPI do
  @moduledoc """
  High-level editor actions for extensions.

  Extensions call these functions from command callbacks instead of
  reaching into `EditorState` internals. Each function accepts editor
  state and returns modified state, matching the extension command
  contract.

  ## Usage in an extension command

      command :my_open, "Open a specific file",
        execute: {MyExtension.Commands, :open_target}

      # In MyExtension.Commands:
      def open_target(state) do
        MingaEditor.Extension.EditorAPI.open_file(state, "/path/to/file.ex")
      end
  """

  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias Minga.Buffer

  @typedoc "Editor state (opaque to extensions)."
  @type state :: EditorState.t()

  @doc "Shows a short notice in the editor."
  @spec notice(state(), String.t()) :: state()
  def notice(state, message) when is_binary(message), do: NoticeWorkflow.publish(state, message)

  @doc "Returns the current directory workspace, or `nil` when there is none."
  @spec project_root(state()) :: String.t() | nil
  def project_root(%EditorState{workspace: %{file_tree: tree}}),
    do: tree.original_root || tree.project_root

  @doc "Returns the active frontend viewport width in columns."
  @spec viewport_cols(state()) :: pos_integer()
  def viewport_cols(%EditorState{frontend: %{terminal_viewport: %{cols: cols}}})
      when is_integer(cols) and cols > 0,
      do: cols

  def viewport_cols(%EditorState{}), do: 80

  @doc "Returns whether the active frontend is a native GUI."
  @spec gui?(state()) :: boolean()
  def gui?(%EditorState{frontend: %{capabilities: capabilities}}),
    do: MingaEditor.Frontend.gui?(capabilities)

  @doc "Resolves the active file's Git worktree, falling back to the selected project."
  @spec git_root(state()) :: {:ok, String.t()} | :not_git
  def git_root(state) do
    case Minga.Git.root_for(active_path(state)) do
      {:ok, _root} = result -> result
      :not_git -> Minga.Git.root_for(project_root(state))
    end
  end

  @doc """
  Opens a file by path in the current window.

  If the file is already open in the active workspace, switches to its
  tab. Otherwise, creates a new buffer and tab for it. Sets a status
  message on failure (file not found, permission error).
  """
  @spec open_file(state(), String.t()) :: state()
  def open_file(state, path) when is_binary(path) do
    abs_path = Path.expand(path)

    case BufferRegistry.open_or_activate_path(state, abs_path, existing_target: :tab) do
      {:ok, updated, _buffer, _status} ->
        MingaEditor.Extension.Sidebar.leave_extension_focus(updated)

      {:error, _reason} ->
        notice(state, "Could not open #{abs_path}")
    end
  end

  @doc """
  Focuses the window showing a specific buffer.

  Finds the window whose buffer matches `buffer_pid` and switches
  focus to it. Returns state unchanged if no window shows that buffer.
  """
  @spec focus_buffer(state(), pid()) :: state()
  def focus_buffer(state, buffer_pid) when is_pid(buffer_pid) do
    case Windows.find_by_buffer(state.workspace.windows, buffer_pid) do
      {window_id, _window} -> MingaEditor.WindowFocus.focus(state, window_id)
      nil -> state
    end
  end

  @doc """
  Opens a file and moves the cursor to a specific line and column.

  Call from an editor callback and return the resulting state. Coordinates are zero-based. If the target already has an open buffer, navigation uses that buffer, including unsaved edits. This is a position, not a revision or heading anchor: recompute or reject a cached location when the text you scanned has changed.
  """
  @spec navigate_to(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  def navigate_to(state, path, line, col \\ 0) when is_binary(path) do
    abs_path = Path.expand(path)
    prev_active = state.workspace.buffers.active
    state = open_file(state, abs_path)

    case state.workspace.buffers.active do
      pid when is_pid(pid) ->
        if pid != prev_active or Buffer.file_path(pid) == abs_path do
          Buffer.move_to(pid, {line, col})
        end

        state

      _ ->
        state
    end
  end

  @doc """
  Returns the absolute path of the file in the active buffer, or `nil` when
  the active buffer has no file (scratch buffer, no buffer, or a dead pid).
  """
  @spec active_path(state()) :: String.t() | nil
  def active_path(state) do
    case state.workspace.buffers.active do
      pid when is_pid(pid) -> safe_file_path(pid)
      _ -> nil
    end
  end

  @doc """
  Returns the pid of the active buffer, or `nil` when there is no live
  active buffer. Use with `Minga.Buffer.content/1` to read the buffer's
  in-memory text (including unsaved edits) rather than the file on disk.
  """
  @spec active_buffer(state()) :: pid() | nil
  def active_buffer(state) do
    case state.workspace.buffers.active do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid, else: nil
      _ -> nil
    end
  end

  @spec safe_file_path(pid()) :: String.t() | nil
  defp safe_file_path(pid) do
    Buffer.file_path(pid)
  catch
    :exit, _ -> nil
  end
end
