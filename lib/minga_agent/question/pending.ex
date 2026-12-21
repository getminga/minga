defmodule MingaAgent.Question.Pending do
  @moduledoc "One admitted clarification and the monitored tool worker or external provider waiting for its result."

  alias MingaAgent.Question
  alias MingaAgent.Question.Target

  @typedoc "Reply destination for a pending question: a native tool worker `GenServer.from()` or an external provider pid with its tool call id."
  @type reply_target :: GenServer.from() | {:provider, pid(), String.t()}

  @enforce_keys [:target, :question, :reply_to, :monitor, :queue_from]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          target: Target.t(),
          question: Question.t(),
          reply_to: reply_target(),
          monitor: reference(),
          queue_from: pos_integer()
        }

  @doc "Returns true when the pending question belongs to an external provider request."
  @spec provider?(t()) :: boolean()
  def provider?(%__MODULE__{reply_to: {:provider, pid, id}}) when is_pid(pid) and is_binary(id),
    do: true

  def provider?(%__MODULE__{}), do: false
end
