defmodule MingaAgent.Question.Pending do
  @moduledoc "One admitted clarification and the monitored tool worker waiting for its result."

  alias MingaAgent.Question
  alias MingaAgent.Question.Target

  @enforce_keys [:target, :question, :reply_to, :monitor, :queue_from]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          target: Target.t(),
          question: Question.t(),
          reply_to: GenServer.from(),
          monitor: reference(),
          queue_from: pos_integer()
        }
end
