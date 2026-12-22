defmodule MingaEditor.MacroReplay do
  @moduledoc """
  Macro recording and replay helpers for the Editor.

  Manages the `MacroRecorder` state during key presses and handles
  macro replay by feeding recorded keys back through the Editor's
  key dispatch.
  """

  alias MingaEditor.ChangeRecorder
  alias MingaEditor.Editing
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.Router
  alias MingaEditor.KeyDispatch
  alias MingaEditor.MacroRecorder
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode

  @type state :: EditorState.t()

  @doc """
  Records a physical key press into the active macro register, unless replaying
  a macro or expanding a dot change into its recorded keys.

  Skips the `q` key that stops recording to avoid including it in
  the recorded macro.
  """
  @spec maybe_record_key(
          state(),
          {non_neg_integer(), non_neg_integer()},
          [Mode.command()]
        ) :: state()
  def maybe_record_key(state, key, commands) do
    if ChangeRecorder.replaying?(Editing.change_recorder(state)) or
         Enum.any?(commands, &match?(:toggle_macro_recording, &1)),
       do: state,
       else: record_step(state, key)
  end

  @doc "Records that a suspended operator was abandoned without recording its uncommitted key."
  @spec record_cancel_pending(state()) :: state()
  def record_cancel_pending(state), do: record_step(state, :cancel_pending)

  @spec record_step(state(), MacroRecorder.step()) :: state()
  defp record_step(state, step) do
    recorder = Editing.macro_recorder(state)

    case MacroRecorder.record_step(recorder, step) do
      ^recorder -> state
      next -> Editing.set_macro_recorder(state, next)
    end
  end

  @doc """
  Replays a macro from the given register.

  Keys enter the editor through normal input dispatch. An input handoff
  reapplies cancellation without sending Escape to a different input owner.
  """
  @spec replay(state(), String.t(), pos_integer()) :: state()
  def replay(state, register, count) do
    rec = Editing.macro_recorder(state)

    case MacroRecorder.get_macro(rec, register) do
      nil ->
        state

      steps ->
        in_replay(state, fn state -> replay_steps(state, steps, steps, count) end)
    end
  end

  @spec in_replay(state(), (state() -> state())) :: state()
  defp in_replay(state, play) do
    state =
      Editing.set_macro_recorder(state, MacroRecorder.start_replay(Editing.macro_recorder(state)))

    state = play.(state)
    Editing.set_macro_recorder(state, MacroRecorder.stop_replay(Editing.macro_recorder(state)))
  end

  @spec replay_steps(state(), [MacroRecorder.step()], [MacroRecorder.step()], pos_integer()) ::
          state()
  defp replay_steps(state, rest, steps, count) do
    cond do
      aborted?(state) ->
        state

      Ordered.suspended_replay?(state) ->
        Ordered.continue_replay(state, &resume_steps(&1, &2, rest, steps, count))

      true ->
        play_next(state, rest, steps, count)
    end
  end

  @spec resume_steps(
          state(),
          Ordered.continuation(),
          [MacroRecorder.step()],
          [MacroRecorder.step()],
          pos_integer()
        ) :: state()
  defp resume_steps(state, inner, rest, steps, count),
    do: in_replay(state, &replay_steps(inner.(&1), rest, steps, count))

  @spec play_next(state(), [MacroRecorder.step()], [MacroRecorder.step()], pos_integer()) ::
          state()
  defp play_next(state, [], _steps, 1), do: state
  defp play_next(state, [], steps, count), do: play_next(state, steps, steps, count - 1)

  defp play_next(state, [step | rest], steps, count) do
    case Ordered.replay_step(state, &replay_step(&1, step)) do
      {:continue, state} -> replay_steps(state, rest, steps, count)
      {:retired, state} -> state
    end
  end

  @spec aborted?(state()) :: boolean()
  defp aborted?(state), do: MacroRecorder.replay_aborted?(Editing.macro_recorder(state))

  @doc "Aborts active playback after a command cannot perform its motion."
  @spec abort(state()) :: state()
  def abort(state) do
    Editing.set_macro_recorder(state, MacroRecorder.abort_replay(Editing.macro_recorder(state)))
  end

  @spec replay_step(state(), MacroRecorder.step()) :: state()
  defp replay_step(state, {codepoint, modifiers}),
    do: Router.route_replay_key(state, codepoint, modifiers)

  defp replay_step(state, :cancel_pending) do
    state
    |> WhichKeyWorkflow.dismiss()
    |> KeyDispatch.cancel_pending()
  end
end
