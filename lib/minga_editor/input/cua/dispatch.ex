defmodule MingaEditor.Input.CUA.Dispatch do
  @moduledoc """
  Input handler for CUA editing mode.

  This replaces `Input.ModeFSM` at the bottom of the surface handler
  stack when the editing model is `:cua`. It processes keys through
  `EditingModel.CUA.process_key/2` and dispatches the resulting
  commands through `MingaEditor.Commands.execute/2`.

  Editing-model-independent prompts still use the shared mode FSM.

  Unlike the vim `ModeFSM` path, CUA dispatch doesn't need:
  - Mode transitions (CUA has no modes)
  - Change recording for dot-repeat (CUA doesn't have dot-repeat)
  - Macro recording (CUA doesn't have macros)
  - Read-only guard for mode transitions (CUA never transitions)

  It does need:
  - Command execution through the same Commands module
  - Break undo coalescing on Enter
  - Post-key housekeeping (reparse, render, completion)
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Buffer
  alias Minga.Editing
  alias MingaEditor.Commands
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.Input.Paste
  alias MingaEditor.Mouse
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    if Editing.owns_next_key?(state) do
      MingaEditor.Input.ModeFSM.handle_key(state, codepoint, modifiers)
    else
      case InFileReview.defer_key(state, codepoint, modifiers) do
        {:held, state} -> {:handled, state}
        :independent -> dispatch_document_key(state, codepoint, modifiers)
      end
    end
  end

  @doc "A raw Space from a reported rail may reach a mode prompt but cannot type in its hidden document."
  @spec handle_reported_rail_space(EditorState.t(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_reported_rail_space(state, modifiers) do
    if Editing.owns_next_key?(state) do
      MingaEditor.Input.ModeFSM.handle_key(state, ?\s, modifiers)
    else
      case document_commands(state, {?\s, modifiers}) do
        [{text, " "}] when text in [:insert_char, :replace_selection] -> {:handled, state}
        _other -> handle_key(state, ?\s, modifiers)
      end
    end
  end

  @spec dispatch_document_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp dispatch_document_key(state, codepoint, modifiers) do
    commands = document_commands(state, {codepoint, modifiers})

    # Break undo coalescing on Enter so each line is a separate undo step
    if codepoint == 0x0D and state.workspace.buffers.active do
      Buffer.break_undo_coalescing(state.workspace.buffers.active)
    end

    {:handled, Enum.reduce(commands, state, &execute_command/2)}
  end

  @doc "Returns the command this direct document key can dispatch without applying it."
  @spec command_for_key(EditorState.t(), Minga.Editing.Model.key()) :: atom() | nil
  def command_for_key(state, key) do
    Enum.find(document_commands(state, key), fn
      command when is_atom(command) and command != :dismiss_selection ->
        MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command)

      _selection_or_text ->
        false
    end)
  end

  @spec document_commands(EditorState.t(), Minga.Editing.Model.key()) ::
          [Minga.Editing.Model.command()]
  defp document_commands(state, key) do
    editing = state.workspace.editing
    cua_state = Minga.Editing.Model.CUA.from_editor(editing.mode, editing.mode_state)
    {_mode, commands, _new_cua_state} = Minga.Editing.Model.CUA.process_key(cua_state, key)
    commands
  end

  @spec execute_command(Minga.Editing.Model.command(), EditorState.t()) :: EditorState.t()
  defp execute_command({:replace_selection, replacement}, state) do
    if MingaEditor.FocusOwner.buffer_edit_target(state) == :document,
      do: Paste.replace_selection(state, replacement),
      else: state
  end

  defp execute_command(:dismiss_selection, state) do
    if MingaEditor.FocusOwner.buffer_edit_target(state) == :document,
      do: %{
        state
        | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
      },
      else: state
  end

  defp execute_command(command, state) do
    if MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command) do
      case Commands.execute(state, command) do
        next when is_map(next) -> next
        {next, _action} -> next
      end
    else
      state
    end
  end

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, text), do: {:handled, Paste.handle(state, text)}

  @impl true
  @spec handle_mouse_at_node(
          EditorState.t(),
          FocusNode.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()
  def handle_mouse_at_node(state, node, row, col, button, mods, event_type, click_count) do
    new_state = Mouse.handle_at_node(state, node, row, col, button, mods, event_type, click_count)
    {:handled, new_state}
  end
end
