defmodule MingaAgent.Hooks.PreCompactPayload do
  @moduledoc """
  Public payload passed to `PreCompact` hooks.

  Sent before a compaction asks the model for a summary. A shell hook receives it as JSON on stdin, and a non-zero exit cancels the compaction (the context stays as it is). A module hook receives the map and can return `{:veto, reason}` to cancel or `{:summary, text}` to supply the summary itself.

  `trigger` is `"manual"` for `/compact`, `"auto"` when the context estimate crossed the threshold, and `"overflow"` when the provider reported the request did not fit. `messages_to_summarize` and `kept_messages` count the messages on each side of the cut, and `instructions` is the `/compact` text, if any.
  """

  @derive {JSON.Encoder,
           only: [
             :event,
             :session_id,
             :trigger,
             :message_count,
             :messages_to_summarize,
             :kept_messages,
             :tokens_before,
             :instructions
           ]}
  @enforce_keys [:message_count]
  defstruct [
    :session_id,
    :message_count,
    :instructions,
    trigger: "manual",
    messages_to_summarize: 0,
    kept_messages: 0,
    tokens_before: 0,
    event: "PreCompact"
  ]

  @typedoc "Payload for a compaction about to run."
  @type t :: %__MODULE__{
          event: String.t(),
          session_id: String.t() | nil,
          trigger: String.t(),
          message_count: non_neg_integer(),
          messages_to_summarize: non_neg_integer(),
          kept_messages: non_neg_integer(),
          tokens_before: non_neg_integer(),
          instructions: String.t() | nil
        }

  @doc "Builds a payload from context information."
  @spec new(non_neg_integer(), String.t() | nil, keyword()) :: t()
  def new(message_count, session_id \\ nil, fields \\ []) when is_integer(message_count) do
    struct!(%__MODULE__{message_count: message_count, session_id: session_id}, fields)
  end

  @doc "Converts the payload to the JSON object shape used on stdin."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = payload) do
    %{
      "event" => payload.event,
      "session_id" => payload.session_id,
      "trigger" => payload.trigger,
      "message_count" => payload.message_count,
      "messages_to_summarize" => payload.messages_to_summarize,
      "kept_messages" => payload.kept_messages,
      "tokens_before" => payload.tokens_before,
      "instructions" => payload.instructions
    }
  end
end
