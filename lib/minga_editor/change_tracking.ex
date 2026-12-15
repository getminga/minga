defmodule MingaEditor.ChangeTracking do
  @moduledoc """
  Change recording and dot-repeat helpers for the Editor.

  Manages the `ChangeRecorder` state during mode transitions and key
  presses. Dot repeat feeds recorded keys back through key dispatch or
  applies a recorded semantic action to the current target.
  """

  alias Minga.Buffer
  alias MingaEditor.ChangeRecorder
  alias MingaEditor.Editing
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode

  @type state :: EditorState.t()

  @doc """
  Records a key press for dot repeat, unless currently replaying.
  """
  @spec maybe_record_change(
          state(),
          Mode.mode(),
          Mode.mode(),
          [Mode.command()],
          {non_neg_integer(), non_neg_integer()}
        ) :: state()
  def maybe_record_change(state, old_mode, new_mode, commands, key) do
    rec = Editing.change_recorder(state)

    if ChangeRecorder.replaying?(rec) do
      state
    else
      rec = update_recorder(rec, old_mode, new_mode, commands, key)
      Editing.set_change_recorder(state, rec)
    end
  end

  @doc "Records the extent of a completed visual line shift for dot repeat."
  @spec record_visual_shift(state(), ChangeRecorder.shift_direction(), pos_integer()) :: state()
  def record_visual_shift(state, direction, line_count) do
    rec = Editing.change_recorder(state)

    if ChangeRecorder.replaying?(rec) do
      state
    else
      Editing.set_change_recorder(
        state,
        ChangeRecorder.record_visual_shift(rec, direction, line_count)
      )
    end
  end

  @doc "Records a join after the command has accepted its range."
  @spec record_join(state(), pos_integer()) :: state()
  def record_join(state, count) do
    rec = Editing.change_recorder(state)
    Editing.set_change_recorder(state, ChangeRecorder.record_join(rec, count))
  end

  @doc "Records a case toggle only once a nonempty span has been accepted."
  @spec record_toggle_case(state(), pos_integer()) :: state()
  def record_toggle_case(state, count) do
    recorder = ChangeRecorder.record_toggle_case(Editing.change_recorder(state), count)
    Editing.set_change_recorder(state, recorder)
  end

  @doc "Records a replacement only after the advised command commits it."
  @spec record_replace(state(), String.t(), pos_integer()) :: state()
  def record_replace(state, char, count) do
    recorder = ChangeRecorder.record_replace(Editing.change_recorder(state), char, count)
    Editing.set_change_recorder(state, recorder)
  end

  @doc "Refused replacement aborts replay; only an insufficient count forgets the last change."
  @spec reject_replace(state(), :insufficient_chars | :read_only) :: state()
  def reject_replace(state, reason) do
    recorder = Editing.change_recorder(state)

    recorder =
      case reason do
        :insufficient_chars -> ChangeRecorder.forget_last_change(recorder)
        :read_only -> ChangeRecorder.cancel_recording(recorder)
      end

    state
    |> Editing.set_change_recorder(recorder)
    |> abort_replay()
    |> MingaEditor.MacroReplay.abort()
  end

  @doc """
  Replays the last recorded change, optionally with a new count.

  Suppresses recording while replaying raw keys. A review decision resolves new units, never the original range or revision.
  """
  @spec replay_last_change(state(), non_neg_integer() | nil) :: state()
  def replay_last_change(state, count) do
    rec = Editing.change_recorder(state)

    case ChangeRecorder.get_last_change(rec) do
      nil ->
        state

      {:review, decision, previous_count} ->
        case state.workspace.buffers.active do
          nil ->
            state

          buffer ->
            InFileReview.decide(state, buffer, {:cursor, count || previous_count}, decision)
        end

      {:visual_shift, direction, line_count} ->
        replay_visual_shift(state, direction, line_count)

      {:toggle_case, previous_count} ->
        KeyDispatch.dispatch_command(state, {:toggle_case, count || previous_count})

      keys ->
        in_replay(state, fn state ->
          replay_keys(state, ChangeRecorder.replace_count(keys, count))
        end)
    end
  end

  # A repeat of a resolved visual extent is one semantic command, not typed
  # input. A macro recording the dot must not also capture synthetic shift keys.
  @spec replay_visual_shift(state(), ChangeRecorder.shift_direction(), pos_integer()) :: state()
  defp replay_visual_shift(%{workspace: %{buffers: %{active: nil}}} = state, _direction, _count),
    do: state

  defp replay_visual_shift(%{workspace: %{buffers: %{active: buf}}} = state, direction, count) do
    if Buffer.read_only?(buf) do
      NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      # The usual operator-mode transition separates normal shifts from the
      # preceding edit. A semantic repeat needs the same undo boundary.
      Buffer.break_undo_coalescing(buf)
      command = if direction == :indent, do: :indent_lines, else: :dedent_lines
      KeyDispatch.dispatch_command(state, {command, count})
    end
  end

  @spec in_replay(state(), (state() -> state())) :: state()
  defp in_replay(state, play) do
    state =
      Editing.set_change_recorder(
        state,
        ChangeRecorder.start_replay(Editing.change_recorder(state))
      )

    state = play.(state)
    Editing.set_change_recorder(state, ChangeRecorder.stop_replay(Editing.change_recorder(state)))
  end

  @spec replay_keys(state(), [ChangeRecorder.key()]) :: state()
  defp replay_keys(state, keys) do
    cond do
      ChangeRecorder.replay_aborted?(Editing.change_recorder(state)) ->
        state

      Ordered.suspended_replay?(state) ->
        Ordered.continue_replay(state, &resume_keys(&1, &2, keys))

      true ->
        case keys do
          [] ->
            state

          [{codepoint, modifiers} | rest] ->
            play_key(state, codepoint, modifiers, rest)
        end
    end
  end

  @spec play_key(state(), non_neg_integer(), non_neg_integer(), [ChangeRecorder.key()]) :: state()
  defp play_key(state, codepoint, modifiers, rest) do
    case Ordered.replay_step(state, &Router.route_replay_key(&1, codepoint, modifiers)) do
      {:continue, state} -> replay_keys(state, rest)
      {:retired, state} -> state
    end
  end

  @spec resume_keys(state(), Ordered.continuation(), [ChangeRecorder.key()]) :: state()
  defp resume_keys(state, inner, keys), do: in_replay(state, &replay_keys(inner.(&1), keys))

  @doc "Stops replay when an attempted edit cannot reach its target."
  @spec abort_replay(state()) :: state()
  def abort_replay(state) do
    Editing.set_change_recorder(
      state,
      ChangeRecorder.abort_replay(Editing.change_recorder(state))
    )
  end

  @doc "Discards a rejected character deletion without replacing the previous dot recording."
  @spec reject_character_delete(state()) :: state()
  def reject_character_delete(state) do
    recorder = Editing.change_recorder(state)

    state
    |> Editing.set_change_recorder(ChangeRecorder.cancel_recording(recorder))
    |> Editing.reset_active_register()
    |> abort_replay()
    |> MingaEditor.MacroReplay.abort()
  end

  # ── Recorder state machine ──────────────────────────────────────────────

  # Already recording: record key and check for change end.
  @spec update_recorder(
          ChangeRecorder.t(),
          Mode.mode(),
          Mode.mode(),
          [Mode.command()],
          ChangeRecorder.key()
        ) :: ChangeRecorder.t()
  defp update_recorder(rec, old_mode, :normal, _commands, key)
       when old_mode in [:insert, :replace] do
    if ChangeRecorder.recording?(rec) do
      rec |> ChangeRecorder.record_key(key) |> ChangeRecorder.stop_recording()
    else
      rec
    end
  end

  # From Normal: mode transition starts recording.
  defp update_recorder(rec, :normal, new_mode, _commands, key)
       when new_mode in [:insert, :replace, :operator_pending] do
    rec |> ChangeRecorder.start_recording() |> ChangeRecorder.record_key(key)
  end

  # From Normal: single-key edit stays in Normal.
  defp update_recorder(rec, :normal, :normal, commands, key) do
    do_update_normal_to_normal(rec, commands, key)
  end

  # A cancelled operator (for example counted line-end on the final line)
  # must not replace the previous dot-repeat recording.
  defp update_recorder(rec, :operator_pending, :normal, [], _key),
    do: ChangeRecorder.cancel_recording(rec)

  # A successful yank is not an edit; keep the prior dot-repeat recording.
  defp update_recorder(rec, :operator_pending, :normal, [command | _], _key)
       when elem(command, 0) in [
              :yank_motion,
              :yank_motion_counted,
              :yank_lines_counted,
              :yank_text_object
            ],
       do: ChangeRecorder.cancel_recording(rec)

  defp update_recorder(rec, :operator_pending, :normal, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
    |> ChangeRecorder.stop_recording()
  end

  defp update_recorder(rec, :operator_pending, :insert, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
  end

  defp update_recorder(rec, :operator_pending, :operator_pending, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
  end

  defp update_recorder(rec, :operator_pending, _new_mode, _commands, _key) do
    ChangeRecorder.cancel_recording(rec)
  end

  defp update_recorder(rec, _old_mode, _new_mode, _commands, key) do
    if ChangeRecorder.recording?(rec) do
      ChangeRecorder.record_key(rec, key)
    else
      rec
    end
  end

  # Handle Normal → Normal: detect edits, pending keys, or motions.
  @spec do_update_normal_to_normal(ChangeRecorder.t(), [Mode.command()], ChangeRecorder.key()) ::
          ChangeRecorder.t()
  defp do_update_normal_to_normal(rec, [], key) do
    ChangeRecorder.buffer_pending_key(rec, key)
  end

  # Register selection is an edit prefix, not a completed command.
  defp do_update_normal_to_normal(rec, [{:select_register, _name}], {codepoint, _} = key)
       when codepoint != 27 do
    ChangeRecorder.buffer_pending_key(rec, key)
  end

  defp do_update_normal_to_normal(rec, commands, key) do
    if Enum.any?(commands, &editing_command?/1) do
      rec
      |> ChangeRecorder.start_recording()
      |> ChangeRecorder.record_key(key)
      |> ChangeRecorder.stop_recording()
    else
      ChangeRecorder.clear_pending(rec)
    end
  end

  @spec editing_command?(Mode.command()) :: boolean()
  defp editing_command?(:delete_at), do: true
  defp editing_command?(:delete_before), do: true
  defp editing_command?({:delete_chars_at, _}), do: true
  defp editing_command?({:delete_chars_before, _}), do: true
  defp editing_command?(:delete_line), do: true
  defp editing_command?({:delete_lines_counted, _}), do: true
  defp editing_command?(:change_line), do: true
  defp editing_command?({:change_lines_counted, _}), do: true
  defp editing_command?(:indent_line), do: true
  defp editing_command?(:dedent_line), do: true
  defp editing_command?(:paste_after), do: true
  defp editing_command?({:paste_after, _}), do: true
  defp editing_command?({:paste_before, _}), do: true
  defp editing_command?(:paste_before), do: true
  defp editing_command?({:delete_motion, _}), do: true
  defp editing_command?({:delete_motion_counted, _, _}), do: true
  defp editing_command?({:change_motion_counted, _, _}), do: true
  defp editing_command?({:indent_lines, _}), do: true
  defp editing_command?({:dedent_lines, _}), do: true
  defp editing_command?(_), do: false
end
