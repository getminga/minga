defmodule MingaEditor.Input.RecoveryNotice do
  @moduledoc "`esc` in Normal mode dismisses the newest error card without clearing the underlying problem."

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.Input.Handler
  alias MingaEditor.State.Feedback

  @impl true
  @spec handle_key(Handler.handler_state(), non_neg_integer(), non_neg_integer()) ::
          Handler.result()
  def handle_key(%{feedback: feedback} = state, 27, 0) do
    if Editing.mode(state) == :normal and not Editing.key_sequence_pending?(state) do
      case Feedback.dismiss_newest_error(feedback) do
        {:dismissed, feedback} -> {:handled, %{state | feedback: feedback}}
        :absent -> {:passthrough, state}
      end
    else
      {:passthrough, state}
    end
  end

  def handle_key(state, _codepoint, _modifiers), do: {:passthrough, state}
end
