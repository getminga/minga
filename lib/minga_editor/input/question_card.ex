defmodule MingaEditor.Input.QuestionCard do
  @moduledoc "Question card keys override transcript navigation only while the card owns focus."
  @behaviour MingaEditor.Input.Handler

  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.Input.Handler
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Handler.result()
  def handle_key(state, cp, mods) do
    case QuestionResponse.focused(state) do
      %PendingQuestion{} = pending ->
        case PendingQuestion.key(
               pending,
               cp,
               mods,
               QuestionResponse.monotonic_now(state)
             ) do
          :passthrough -> {:passthrough, state}
          transition -> {:handled, QuestionResponse.apply_transition(state, transition)}
        end

      nil ->
        {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Handler.result()
  def handle_paste(state, text) do
    case QuestionResponse.focused(state) do
      %PendingQuestion{} = pending ->
        {:handled,
         QuestionResponse.apply_transition(state, {:stay, PendingQuestion.paste(pending, text)})}

      nil ->
        {:passthrough, state}
    end
  end
end
