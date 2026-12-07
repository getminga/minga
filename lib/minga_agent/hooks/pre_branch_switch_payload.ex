defmodule MingaAgent.Hooks.PreBranchSwitchPayload do
  @moduledoc """
  Public payload passed to `PreBranchSwitch` hooks, Minga's form of pi's `session_before_tree`.

  Sent before the conversation moves to another branch, whether or not the user asked for a summary of the branch being left. A shell hook receives it as JSON on stdin, and a non-zero exit cancels the move (the conversation stays where it is). A module hook receives the map and can return `{:veto, reason}` to cancel or, when `summarize` is true, `{:summary, text}` to supply the summary itself.

  `target` is `"turn"` for `/branch <turn>` and `"branch"` for `/switch <branch>`, and `target_index` is the number the user gave. `messages_to_summarize` counts the messages of the branch being left that a summary would cover, and `instructions` is the user's summary focus, if any.
  """

  @derive {JSON.Encoder,
           only: [
             :event,
             :session_id,
             :target,
             :target_index,
             :summarize,
             :messages_to_summarize,
             :instructions
           ]}
  @enforce_keys [:target, :target_index]
  defstruct [
    :session_id,
    :target,
    :target_index,
    :instructions,
    summarize: false,
    messages_to_summarize: 0,
    event: "PreBranchSwitch"
  ]

  @typedoc "Payload for a move to another branch."
  @type t :: %__MODULE__{
          event: String.t(),
          session_id: String.t() | nil,
          target: String.t(),
          target_index: non_neg_integer(),
          summarize: boolean(),
          messages_to_summarize: non_neg_integer(),
          instructions: String.t() | nil
        }

  @doc "Builds a payload for a move to `target`."
  @spec new(String.t(), non_neg_integer(), String.t() | nil, keyword()) :: t()
  def new(target, target_index, session_id \\ nil, fields \\ [])
      when target in ["turn", "branch"] and is_integer(target_index) do
    struct!(
      %__MODULE__{target: target, target_index: target_index, session_id: session_id},
      fields
    )
  end

  @doc "Converts the payload to the JSON object shape used on stdin."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = payload) do
    %{
      "event" => payload.event,
      "session_id" => payload.session_id,
      "target" => payload.target,
      "target_index" => payload.target_index,
      "summarize" => payload.summarize,
      "messages_to_summarize" => payload.messages_to_summarize,
      "instructions" => payload.instructions
    }
  end
end
