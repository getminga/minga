defmodule MingaEditor.Input.TextCommit do
  @moduledoc """
  Admits one native text commit. CUA document input is one literal bulk edit;
  other editing models and keyboard owners retain their ordered key semantics.
  Marked document composition names the source that owned it, never a later pane.
  """

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.DocumentSelection
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State

  @type origin ::
          :ordered
          | {:ordered, KeyBinding.displayed()}
          | {:document, pos_integer(), pos_integer()}
          | {:document, pos_integer(), pos_integer(), KeyBinding.displayed()}

  @doc "Routes a complete text commit without splitting a CUA document replacement into separate edits."
  @spec handle(State.t(), origin(), String.t()) :: State.t()
  def handle(state, _origin, ""), do: state

  def handle(state, :ordered, text), do: handle(state, {:ordered, :legacy}, text)

  def handle(state, {:ordered, witness}, text) do
    state = ShellWorkflow.ensure_available(state)

    cond do
      match?(%{editing: true}, MingaEditor.Agent.QuestionResponse.focused(state)) ->
        Router.route_paste(state, text, witness)

      witness not in [:legacy, :unowned] and FocusOwner.document_keyboard?(state) ->
        refuse_unverified_commit(state, witness)

      FocusOwner.cua_document_input?(state) ->
        Router.route_paste(state, text, witness)

      true ->
        replay_keys(state, text, witness)
    end
  end

  def handle(state, {:document, window_id, presentation_id}, text),
    do: handle(state, {:document, window_id, presentation_id, :legacy}, text)

  def handle(state, {:document, window_id, presentation_id, witness}, text)
      when witness in [:legacy, :unowned] do
    state = ShellWorkflow.ensure_available(state)
    buffer = state.workspace.buffers.active
    reader = state.render.text_interaction_reader

    if reader && is_pid(buffer) && FocusOwner.document_keyboard?(state) &&
         FocusOwner.derive(state).window_id == window_id do
      case Reader.source_revision(reader, window_id, presentation_id) do
        {:ok, {^buffer, version, sequence}} when is_integer(sequence) ->
          admit_presented_text(state, buffer, version, sequence, text)

        _stale ->
          state
      end
    else
      state
    end
  end

  def handle(state, {:document, _window_id, _presentation_id, witness}, _text) do
    state
    |> ShellWorkflow.ensure_available()
    |> refuse_unverified_commit(witness)
  end

  @spec refuse_unverified_commit(State.t(), KeyBinding.displayed()) :: State.t()
  defp refuse_unverified_commit(state, :unknown) do
    NoticeWorkflow.publish(state, "Key not accepted yet; waiting for display focus after restart")
  end

  defp refuse_unverified_commit(state, %KeyBinding{}) do
    NoticeWorkflow.publish(state, "Key not accepted; its drawer is no longer open")
  end

  @spec admit_presented_text(State.t(), pid(), non_neg_integer(), non_neg_integer(), String.t()) ::
          State.t()
  defp admit_presented_text(state, buffer, version, sequence, text) do
    case InFileReview.defer_reject_input(state, buffer, {:ime, buffer, {version, sequence}, text}) do
      {:held, state} -> state
      :independent -> commit_to_source(state, buffer, version, sequence, text)
    end
  end

  @doc "Revalidates a text commit whose exact presentation was admitted before a write."
  @spec replay(State.t(), pid(), {non_neg_integer(), non_neg_integer()}, String.t()) :: State.t()
  def replay(state, buffer, {version, sequence}, text) do
    if FocusOwner.document_keyboard?(state),
      do: commit_to_source(state, buffer, version, sequence, text),
      else: state
  end

  defp commit_to_source(state, buffer, version, sequence, text) do
    cond do
      Minga.Editing.active_model(state) == Minga.Editing.Model.CUA ->
        edit_presented_document(state, buffer, version, sequence, text)

      Buffer.sync_revision(buffer) == {version, sequence} ->
        replay_keys(state, text)

      true ->
        state
    end
  end

  defp edit_presented_document(state, buffer, version, sequence, text) do
    case DocumentSelection.capture(state) do
      %DocumentSelection{} = selection ->
        # Capture the range before reading the source revision; replace also
        # checks its cursor/change sequence in the same buffer turn as the edit.
        if Buffer.sync_revision(buffer) == {version, sequence},
          do: DocumentSelection.replace(state, selection, text),
          else: state

      nil ->
        insert_at_presented_caret(state, buffer, version, sequence, text)
    end
  end

  defp insert_at_presented_caret(state, buffer, version, sequence, text) do
    with %CursorContext{version: ^version, sequence: ^sequence} = ctx <-
           Buffer.cursor_context(buffer),
         {:error, :read_only} <-
           Buffer.replace_byte_range_if_snapshot(
             buffer,
             CursorContext.identity(ctx),
             CursorContext.position(ctx),
             0,
             text
           ) do
      NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      _edited_or_stale -> state
    end
  end

  @spec replay_keys(State.t(), String.t(), KeyBinding.displayed()) :: State.t()
  defp replay_keys(state, text, witness \\ :legacy),
    do: replay_codepoints(state, String.to_charlist(text), witness)

  @spec replay_codepoints(State.t(), [non_neg_integer()], KeyBinding.displayed()) :: State.t()
  defp replay_codepoints(state, [], _witness), do: state

  defp replay_codepoints(state, [codepoint | rest] = keys, witness) do
    if Ordered.suspended_replay?(state) do
      Ordered.continue_replay(state, &play_step(&1, &2, keys, witness))
    else
      play_step(state, &Router.route_key(&1, codepoint, 0, {0, false}, witness), rest, witness)
    end
  end

  @spec play_step(State.t(), Ordered.continuation(), [non_neg_integer()], KeyBinding.displayed()) ::
          State.t()
  defp play_step(state, step, rest, witness) do
    case Ordered.replay_step(state, step) do
      {:continue, next} ->
        notice_published? =
          witness not in [:legacy, :unowned] and NoticeWorkflow.message(next) != nil

        if not notice_published? and
             MingaEditor.Input.Target.text_commit_owner_unchanged?(state, next) do
          replay_codepoints(next, rest, witness)
        else
          next
        end

      {:retired, next} ->
        next
    end
  end
end
