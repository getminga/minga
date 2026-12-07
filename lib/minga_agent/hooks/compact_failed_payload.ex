defmodule MingaAgent.Hooks.CompactFailedPayload do
  @moduledoc """
  Public payload passed to `CompactFailed` hooks.

  Sent after a compaction fails or is cancelled, so a hook can report it. The conversation is unchanged when this runs. `trigger` is `"manual"`, `"auto"` or `"overflow"`, and `reason` is the failure as shown in the transcript.
  """

  @derive {JSON.Encoder, only: [:event, :session_id, :trigger, :reason]}
  @enforce_keys [:trigger, :reason]
  defstruct [:session_id, :trigger, :reason, event: "CompactFailed"]

  @typedoc "Payload for a compaction that did not change the conversation."
  @type t :: %__MODULE__{
          event: String.t(),
          session_id: String.t() | nil,
          trigger: String.t(),
          reason: String.t()
        }

  @doc "Builds a payload."
  @spec new(String.t() | nil, String.t(), String.t()) :: t()
  def new(session_id, trigger, reason) when is_binary(trigger) and is_binary(reason),
    do: %__MODULE__{session_id: session_id, trigger: trigger, reason: reason}

  @doc "Converts the payload to the JSON object shape used on stdin."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = payload) do
    %{
      "event" => payload.event,
      "session_id" => payload.session_id,
      "trigger" => payload.trigger,
      "reason" => payload.reason
    }
  end
end
