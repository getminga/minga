defmodule MingaAgent.Session.Outcome do
  @moduledoc """
  Complete model-continuation outcome returned by a provider worker.

  Request identity and the source conversation revision let Session reject a
  late or duplicate outcome without changing the durable boundary.

  A `yielded?` outcome ends the request between tool rounds without a new response, because Session asked for a compaction or a model switch before the next model request. Its messages are exactly the completed tool round's dispatch source.
  """

  alias MingaAgent.Session.Request
  alias ReqLLM.Message

  @enforce_keys [:request_id, :turn_id, :conversation_revision, :messages]
  defstruct version: 1,
            request_id: nil,
            turn_id: nil,
            conversation_revision: 0,
            messages: [],
            epoch_id: :unknown,
            yielded?: false

  @type t :: %__MODULE__{
          version: pos_integer(),
          request_id: String.t(),
          turn_id: pos_integer(),
          conversation_revision: non_neg_integer(),
          messages: [Message.t()],
          epoch_id: MingaAgent.Session.PrefixStore.epoch_ref(),
          yielded?: boolean()
        }

  @doc "Builds a completed outcome for the exact request snapshot."
  @spec new(Request.t(), [Message.t()]) :: t()
  def new(%Request{} = request, messages) when is_list(messages) do
    %__MODULE__{
      request_id: request.request_id,
      turn_id: request.turn_id,
      conversation_revision: request.conversation_revision,
      messages: messages,
      epoch_id: request.epoch_id
    }
  end

  @doc "Builds the outcome of a request that stops between tool rounds so Session can compact or switch models; `messages` is the round's exact dispatch source."
  @spec yielded(Request.t(), [Message.t()]) :: t()
  def yielded(%Request{} = request, messages) when is_list(messages),
    do: %{new(request, messages) | yielded?: true}
end
