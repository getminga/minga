defmodule MingaEditor.Input.Paste do
  @moduledoc """
  Applies decoded paste input to the focused minibuffer or document input owner.

  Document paste is one bulk buffer edit. Characterwise and linewise visual selections keep their respective Buffer-owned replacement semantics; otherwise text is inserted at the active caret without deleting adjacent text.
  """

  alias Minga.Buffer
  alias Minga.Mode.CommandState
  alias Minga.Mode.EvalState
  alias Minga.Mode.SearchPromptState
  alias Minga.Mode.SearchState
  alias Minga.Mode.VisualState
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Editing
  alias MingaEditor.FocusOwner
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState

  @typep paste_result :: :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}

  @doc "Applies a decoded paste to the active text input owner."
  @spec handle(EditorState.t(), String.t()) :: EditorState.t()
  def handle(%{session: %{pending_quit: %MingaEditor.State.QuitPrompt{}}} = state, _text),
    do: state

  def handle(%{workspace: %{editing: %{mode: mode}}} = state, _text)
      when mode in [:substitute_confirm, :tool_confirm, :extension_confirm, :delete_confirm],
      do: state

  def handle(state, ""), do: state

  def handle(
        %{workspace: %{editing: %{mode: :command, mode_state: %CommandState{}}}} = state,
        text
      ) do
    state
    |> Editing.update_mode_state(fn mode_state ->
      CommandState.insert_text(mode_state, text)
    end)
    |> KeyDispatch.refresh_command_completion()
  end

  def handle(
        %{workspace: %{editing: %{mode: :search, mode_state: %SearchState{}}}} = state,
        text
      ) do
    state
    |> Editing.update_mode_state(fn mode_state ->
      %{mode_state | input: mode_state.input <> text}
    end)
    |> MingaEditor.dispatch_command(:incremental_search)
  end

  def handle(
        %{workspace: %{editing: %{mode: :search_prompt, mode_state: %SearchPromptState{}}}} =
          state,
        text
      ) do
    Editing.update_mode_state(state, fn mode_state ->
      %{mode_state | input: mode_state.input <> text}
    end)
  end

  def handle(
        %{workspace: %{editing: %{mode: :eval, mode_state: %EvalState{}}}} = state,
        text
      ) do
    Editing.update_mode_state(state, fn mode_state ->
      %{mode_state | input: mode_state.input <> text}
    end)
  end

  def handle(%{workspace: %{keymap_scope: :editor}} = state, text) do
    if FocusOwner.buffer_edit_target(state) == :document,
      do: paste_document(state, text),
      else: state
  end

  def handle(state, _text), do: state

  @spec paste_document(EditorState.t(), String.t()) :: EditorState.t()
  defp paste_document(state, text) do
    case InFileReview.defer_paste(state, text) do
      {:held, state} -> state
      :independent -> apply_document_paste(state, text)
    end
  end

  @spec apply_document_paste(EditorState.t(), String.t()) :: EditorState.t()
  defp apply_document_paste(%{workspace: %{editing: %{mode: :visual}}} = state, text),
    do: replace_selection(state, text)

  defp apply_document_paste(%{workspace: %{buffers: %{active: buf}}} = state, text) do
    buf
    |> isolate_undo(fn -> Buffer.insert_text(buf, text) end)
    |> finish_insertion_paste(state)
  end

  @doc "Replaces the focused document selection as one edit, without copying it to a register."
  @spec replace_selection(
          EditorState.t(),
          String.t() | :line_break,
          Minga.Buffer.Cursor.checkpoint() | :current
        ) :: EditorState.t()
  def replace_selection(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode: :visual, mode_state: %VisualState{} = visual}
          }
        } = state,
        replacement,
        checkpoint \\ :current
      ) do
    kind = if visual.visual_type == :line, do: :linewise, else: :characterwise

    anchor =
      if checkpoint == :current,
        do:
          MingaEditor.Commands.Visual.prepare_selection_anchor(
            state,
            buf,
            kind,
            visual.visual_anchor
          ),
        else: visual.visual_anchor

    buf
    |> Buffer.replace_selection(kind, anchor, replacement, checkpoint)
    |> finish_selection_paste(state)
  end

  @spec isolate_undo(pid(), (-> paste_result())) :: paste_result()
  defp isolate_undo(buf, edit) do
    :ok = Buffer.break_undo_coalescing(buf)
    result = edit.()

    if result == :ok do
      :ok = Buffer.break_undo_coalescing(buf)
    end

    result
  end

  @spec finish_selection_paste(paste_result() | {:error, :stale}, EditorState.t()) ::
          EditorState.t()
  defp finish_selection_paste(:ok, state) do
    state = CompletionHandling.dismiss(state)

    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
    }
  end

  defp finish_selection_paste({:error, :stale}, state), do: state
  defp finish_selection_paste({:error, :read_only}, state), do: read_only_notice(state)

  # The buffer rejected the replacement and is unchanged, so the selection stays for another try.
  defp finish_selection_paste({:error, reason}, state),
    do: NoticeWorkflow.publish(state, "Paste failed: #{inspect(reason)}")

  @spec finish_insertion_paste(paste_result(), EditorState.t()) :: EditorState.t()
  defp finish_insertion_paste(:ok, %{workspace: %{editing: %{mode: :insert}}} = state) do
    state
    |> Editing.update_mode_state(fn mode_state -> %{mode_state | insert_changed: true} end)
    |> CompletionHandling.dismiss()
  end

  defp finish_insertion_paste(:ok, state), do: CompletionHandling.dismiss(state)
  defp finish_insertion_paste({:error, :read_only}, state), do: read_only_notice(state)

  @spec read_only_notice(EditorState.t()) :: EditorState.t()
  defp read_only_notice(state), do: NoticeWorkflow.publish(state, "Buffer is read-only")
end
