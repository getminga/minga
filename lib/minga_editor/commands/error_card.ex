defmodule MingaEditor.Commands.ErrorCard do
  @moduledoc """
  `SPC !` and a letter: runs that letter's action on the newest error card, the one nearest the modeline.

  The card's own action list decides what each letter does (`Minga`'s extension install card has Retry on `r` and Show output on `o`), so one prefix serves every card, and a letter the card does not show does nothing. The action runs as a click on its button does: the card closes and its command runs. `docs/design/keys.md` owns the keys.
  """

  use MingaEditor.Commands.Provider

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.Notification.Action
  alias MingaEditor.UI.NotificationCenter

  @commands %{"r" => :error_card_action_r, "o" => :error_card_action_o}

  @doc "The command `SPC !` and `letter` runs."
  @spec command_for(String.t()) :: atom()
  def command_for(letter) when is_map_key(@commands, letter), do: Map.fetch!(@commands, letter)

  @doc "Runs the newest error card's action for `letter`, or nothing when the card has none."
  @spec run(EditorState.t(), String.t()) :: EditorState.t()
  def run(%EditorState{} = state, letter) when is_binary(letter) do
    with %Notification{id: id} = card <-
           NotificationCenter.newest_error(state.feedback.notifications),
         %Action{dispatch: dispatch} <- Notification.letter_action(card, letter) do
      run_dispatch(state, id, dispatch)
    else
      _no_card_or_letter -> state
    end
  end

  @spec run_dispatch(EditorState.t(), Notification.id(), Notification.Action.dispatch()) ::
          EditorState.t()
  defp run_dispatch(state, id, {:command, command}) do
    state
    |> then(&%{&1 | feedback: Feedback.dismiss_notification(&1.feedback, id)})
    |> MingaEditor.Commands.execute(command)
    |> settled()
  end

  defp run_dispatch(state, id, {:job, {source, job}}) do
    state
    |> then(&%{&1 | feedback: Feedback.dismiss_notification(&1.feedback, id)})
    |> MingaEditor.Extension.AsyncJob.submit(source, job)
  end

  defp run_dispatch(state, _id, _dispatch), do: state

  @spec settled(EditorState.t() | {EditorState.t(), term()}) :: EditorState.t()
  defp settled({%EditorState{} = state, _action}), do: state
  defp settled(%EditorState{} = state), do: state

  command(:error_card_action_r, "Error card action r",
    requires_buffer: false,
    execute: &run(&1, "r")
  )

  command(:error_card_action_o, "Error card action o",
    requires_buffer: false,
    execute: &run(&1, "o")
  )
end
