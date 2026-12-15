defmodule MingaEditor.ModeTransitions do
  @moduledoc """
  Mode state adjustments during vim mode transitions.

  When entering visual, command, eval, or search mode, the mode state
  struct needs initialization, such as capturing the cursor as a visual anchor or capturing the selected lines for the command prompt.
  """

  alias Minga.Buffer
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode
  alias Minga.Mode.CommandState
  alias Minga.Mode.EvalState
  alias Minga.Mode.VisualState

  @doc """
  Adjusts mode_state when transitioning between modes.

  Handles visual anchor capture, CommandState/EvalState initialization,
  and search cursor preservation.
  """
  @spec adjust(Mode.state(), Mode.mode(), Mode.mode(), EditorState.t()) :: Mode.state()

  # Entering visual mode: capture cursor as selection anchor.
  def adjust(mode_state, old_mode, :visual, %{workspace: %{buffers: %{active: buf}}})
      when old_mode != :visual and is_pid(buf) do
    {snapshot, anchor} = Buffer.file_cursor_marker(buf)
    VisualState.set_anchor(mode_state, anchor, {buf, snapshot})
  end

  # Entering insert mode starts a fresh insert-change session.
  def adjust(%{insert_changed: _} = mode_state, old_mode, :insert, _state)
      when old_mode != :insert do
    %{mode_state | insert_changed: false}
  end

  def adjust(
        _mode_state,
        :visual,
        :command,
        %{
          workspace: %{
            buffers: %{active: buffer},
            editing: %{mode_state: %VisualState{visual_anchor: {anchor, _col}}}
          }
        }
      )
      when is_pid(buffer) do
    revision = Buffer.sync_revision(buffer)
    {cursor, _col} = Buffer.cursor(buffer)
    CommandState.for_visual(buffer, revision, anchor, cursor)
  end

  # Entering command mode: ensure CommandState.
  def adjust(mode_state, old_mode, :command, _state) when old_mode != :command do
    case mode_state do
      %CommandState{} -> mode_state
      _ -> %CommandState{}
    end
  end

  # Entering eval mode: ensure EvalState.
  def adjust(mode_state, old_mode, :eval, _state) when old_mode != :eval do
    case mode_state do
      %EvalState{} -> mode_state
      _ -> %EvalState{}
    end
  end

  # Entering search mode: capture cursor for restore on Escape.
  def adjust(
        %Minga.Mode.SearchState{} = mode_state,
        old_mode,
        :search,
        %{workspace: %{buffers: %{active: buf}}}
      )
      when old_mode != :search and is_pid(buf) do
    cursor = Buffer.cursor(buf)
    %{mode_state | original_cursor: cursor}
  end

  # Entering normal or insert mode: ensure base Mode.State.
  def adjust(mode_state, old_mode, new_mode, _state)
      when new_mode in [:normal, :insert] and old_mode != new_mode do
    case mode_state do
      %Minga.Mode.State{} -> mode_state
      _ -> Mode.initial_state()
    end
  end

  # All other transitions: pass through.
  def adjust(mode_state, _old_mode, _new_mode, _state), do: mode_state
end
