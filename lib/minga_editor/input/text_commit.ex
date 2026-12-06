defmodule MingaEditor.Input.TextCommit do
  @moduledoc """
  Admits one native text commit. CUA document input is one literal bulk edit;
  other editing models and keyboard owners retain their ordered key semantics.
  Marked document composition names the source that owned it, never a later pane.
  """

  alias Minga.Buffer
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.DocumentSelection
  alias MingaEditor.Input.Router
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State

  @type origin :: :ordered | {:document, pos_integer(), pos_integer()}

  @doc "Routes a complete text commit without splitting a CUA document replacement into separate edits."
  @spec handle(State.t(), origin(), String.t()) :: State.t()
  def handle(state, _origin, ""), do: state

  def handle(state, :ordered, text) do
    state = ShellWorkflow.ensure_available(state)

    if cua_document?(state),
      do: Router.route_paste(state, text),
      else: replay_keys(state, text)
  end

  def handle(state, {:document, window_id, presentation_id}, text) do
    state = ShellWorkflow.ensure_available(state)
    buffer = state.workspace.buffers.active
    reader = state.render.text_interaction_reader

    if reader && is_pid(buffer) && document_owner?(state) &&
         FocusOwner.derive(state).window_id == window_id do
      case Reader.source(reader, window_id, presentation_id) do
        {:ok, {^buffer, version}} -> commit_to_source(state, buffer, version, text)
        _stale -> state
      end
    else
      state
    end
  end

  defp commit_to_source(state, buffer, version, text) do
    cond do
      Minga.Editing.active_model(state) == Minga.Editing.Model.CUA ->
        edit_presented_document(state, buffer, version, text)

      Buffer.version(buffer) == version ->
        replay_keys(state, text)

      true ->
        state
    end
  end

  # A CUA-owned which-key sequence is independent of the mode FSM. It and
  # every other keyboard surface must continue to receive ordinary keys.
  defp cua_document?(state) do
    Minga.Editing.active_model(state) == Minga.Editing.Model.CUA and document_owner?(state)
  end

  defp document_owner?(
         %State{
           shell_runtime: %{state: %TraditionalState{whichkey: %{node: nil}}},
           workspace: %{keymap_scope: :editor}
         } = state
       ) do
    FocusOwner.derive(state).surface == :editor and
      FocusOwner.buffer_edit_target(state) == :document
  end

  defp document_owner?(_state), do: false

  defp edit_presented_document(state, buffer, version, text) do
    case DocumentSelection.capture(state) do
      %DocumentSelection{} = selection ->
        # Capture the range before reading the source revision; replace also
        # checks its cursor/change sequence in the same buffer turn as the edit.
        if Buffer.version(buffer) == version,
          do: DocumentSelection.replace(state, selection, text),
          else: state

      nil ->
        insert_at_presented_caret(state, buffer, version, text)
    end
  end

  defp insert_at_presented_caret(state, buffer, version, text) do
    with {^version, position} <- Buffer.inspection_marker(buffer),
         {:error, :read_only} <-
           Buffer.replace_byte_range_if_version(buffer, version, position, 0, text) do
      NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      _edited_or_stale -> state
    end
  end

  defp replay_keys(state, text) do
    Enum.reduce(String.to_charlist(text), state, fn codepoint, current ->
      Router.route_key(current, codepoint, 0)
    end)
  end
end
