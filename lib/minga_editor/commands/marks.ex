defmodule MingaEditor.Commands.Marks do
  @moduledoc """
  Mark commands: set a mark, jump to a mark (line or exact), jump to the
  last cursor position, and walk the jump list (`⌃O`, `⌃I`, `SPC s j`).

  Successful jumps mark the window's authoritative-scroll marker (#2652) in
  their success branch, so a jump landing on the same committed top still
  discards a frontend-held local scroll offset. A jump to an unset mark (or
  with no last position) is a no-op and deliberately does not mark.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias MingaEditor.BufferActivation
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Editing
  alias MingaEditor.JumpList
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.JumpListSource
  alias Minga.Mode

  @type state :: EditorState.t()

  @command_specs [
    {:jump_to_last_pos_line, "Jump to last position (line)", true},
    {:jump_to_last_pos_exact, "Jump to last position (exact)", true},
    {:jump_back, "Jump back in the jump list", true},
    {:jump_forward, "Jump forward in the jump list", true}
  ]

  @spec execute(state(), Mode.command()) :: state()

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:set_mark, char})
      when is_binary(char) and is_pid(buf) do
    :ok = Buffer.set_local_mark(buf, char)
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:jump_to_mark_line, char})
      when is_binary(char) and is_pid(buf),
      do: jump_to_local_mark(state, buf, char, :line)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:jump_to_mark_exact, char})
      when is_binary(char) and is_pid(buf),
      do: jump_to_local_mark(state, buf, char, :exact)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, command)
      when is_pid(buf) and command in [:jump_to_last_pos_line, :jump_to_last_pos_exact] do
    case Editing.last_jump_pos(state) do
      nil ->
        state

      last_pos ->
        current_pos = Buffer.cursor(buf)
        Buffer.move_to(buf, last_pos_target(buf, last_pos, command))

        workspace = MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
        Editing.set_last_jump_pos(%{state | workspace: workspace}, current_pos)
    end
  end

  def execute(state, command) when command in [:jump_to_last_pos_line, :jump_to_last_pos_exact],
    do: state

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :jump_back) when is_pid(buf) do
    position = Buffer.cursor(buf)
    walk(state, JumpList.back(Editing.jump_list(state), buf, position), :back)
  end

  def execute(state, :jump_forward),
    do: walk(state, JumpList.forward(Editing.jump_list(state)), :forward)

  @spec last_pos_target(
          pid(),
          Buffer.position(),
          :jump_to_last_pos_line | :jump_to_last_pos_exact
        ) ::
          Buffer.position()
  defp last_pos_target(buf, {last_line, _}, :jump_to_last_pos_line) do
    {content, _} = Buffer.content_and_cursor(buf)
    Minga.Editing.first_non_blank(Document.new(content), {last_line, 0})
  end

  defp last_pos_target(_buf, pos, :jump_to_last_pos_exact), do: pos

  @spec jump_to_local_mark(state(), pid(), String.t(), :line | :exact) :: state()
  defp jump_to_local_mark(state, buf, name, kind) do
    case Buffer.jump_to_local_mark(buf, name, kind) do
      :unset ->
        state

      {:ok, current_pos, target} ->
        state = %{
          state
          | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
        }

        Helpers.save_jump_pos(state, current_pos, target)
    end
  end

  commands(@command_specs)

  command(:jump_list, "Jump list",
    requires_buffer: false,
    execute: &JumpListSource.open/1
  )

  @doc "Follows a captured jump picker entry only while that exact entry is still live."
  @spec jump_to_entry(state(), JumpList.entry()) :: state()
  def jump_to_entry(state, {buffer, _position} = entry) do
    if buffer in state.workspace.buffers.list and Process.alive?(buffer) do
      walk(state, JumpList.go_to_entry(Editing.jump_list(state), entry), :pick)
    else
      state
    end
  end

  @typep step :: {:ok, JumpList.entry(), JumpList.t()} | :none
  @typep direction :: :back | :forward | :pick

  # Follows the entry a step landed on. An entry in a closed buffer is forgotten,
  # and the walk continues in the same direction from where that entry was.
  # Each retry forgets at least one entry, so the walk ends.
  @spec walk(state(), step(), direction()) :: state()
  defp walk(state, :none, _direction), do: state

  defp walk(state, {:ok, {buffer, position}, walked}, direction) do
    case Enum.find_index(state.workspace.buffers.list, &(&1 == buffer)) do
      nil ->
        forgotten = JumpList.forget_buffer(walked, buffer)

        state
        |> Editing.walk_jump_list(forgotten)
        |> walk(step_past_forgotten(forgotten, direction), direction)

      index ->
        state
        |> Editing.walk_jump_list(walked)
        |> follow(buffer, index, position)
    end
  end

  # After forgetting the entry the walk landed on, the list's index is the first entry after it.
  @spec step_past_forgotten(JumpList.t(), direction()) :: step()
  defp step_past_forgotten(jump_list, :forward), do: JumpList.go_to(jump_list, jump_list.index)
  defp step_past_forgotten(jump_list, :back), do: JumpList.go_to(jump_list, jump_list.index - 1)
  defp step_past_forgotten(_jump_list, :pick), do: :none

  @spec follow(state(), pid(), non_neg_integer(), Buffer.position()) :: state()
  defp follow(state, buffer, index, position) do
    state =
      if state.workspace.buffers.active == buffer,
        do: state,
        else: BufferActivation.activate(state, index, record_jump?: false)

    Buffer.move_to(buffer, position)
    %{state | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)}
  end
end
