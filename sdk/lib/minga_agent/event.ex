defmodule MingaAgent.Event do
  @moduledoc """
  Provider-agnostic event structs sent from a `MingaAgent.Provider` to the subscribing `MingaAgent.Session`.

  This is a compile-time stub.
  """

  @typedoc "Token usage statistics from a completed response."
  @type token_usage :: MingaAgent.TurnUsage.t()

  @typedoc "Union of all agent event types."
  @type t ::
          agent_start()
          | agent_end()
          | text_delta()
          | retry_scheduled()
          | thinking_delta()
          | tool_start()
          | tool_executing()
          | tool_update()
          | tool_waiting_for_save()
          | tool_end()
          | tool_approval()
          | question_request()
          | tool_file_changed()
          | system_message()
          | context_usage()
          | turn_limit_reached()
          | error()

  @type agent_start :: %__MODULE__.AgentStart{}
  @type agent_end :: %__MODULE__.AgentEnd{usage: token_usage() | nil, outcome: term()}
  @type text_delta :: %__MODULE__.TextDelta{delta: String.t()}
  @type retry_scheduled :: %__MODULE__.RetryScheduled{
          attempt: pos_integer(),
          delay_ms: non_neg_integer(),
          reason: String.t()
        }
  @type thinking_delta :: %__MODULE__.ThinkingDelta{delta: String.t()}
  @type tool_start :: %__MODULE__.ToolStart{
          tool_call_id: String.t(),
          name: String.t(),
          args: map(),
          invocation_key: term(),
          entry_id: pos_integer() | nil,
          execution: :waiting | :running
        }
  @type tool_executing :: %__MODULE__.ToolExecuting{
          invocation_key: {String.t(), String.t(), String.t()},
          monotonic_ms: integer(),
          unix_ms: non_neg_integer()
        }
  @type tool_update :: %__MODULE__.ToolUpdate{
          tool_call_id: String.t(),
          name: String.t(),
          partial_result: String.t()
        }
  @type tool_waiting_for_save :: %__MODULE__.ToolWaitingForSave{
          tool_call_id: String.t(),
          name: String.t(),
          path: String.t(),
          buffer: pid()
        }
  @type tool_end :: %__MODULE__.ToolEnd{
          tool_call_id: String.t(),
          name: String.t(),
          outcome: :complete | :error | :denied | :cancelled,
          reason: atom() | nil,
          result: String.t(),
          output: term(),
          is_error: boolean()
        }
  @type tool_approval :: %__MODULE__.ToolApproval{
          tool_call_id: String.t(),
          name: String.t(),
          args: map(),
          reply_to: pid()
        }
  @type question_request :: %__MODULE__.QuestionRequest{
          tool_call_id: String.t(),
          question: map() | struct(),
          reply_to: pid()
        }
  @type tool_file_changed :: %__MODULE__.ToolFileChanged{
          tool_call_id: String.t(),
          path: String.t(),
          before_content: String.t() | :absent,
          after_content: String.t() | :absent
        }
  @type system_message :: %__MODULE__.SystemMessage{message: String.t(), level: atom()}
  @type context_usage :: %__MODULE__.ContextUsage{
          estimated_tokens: non_neg_integer(),
          context_limit: non_neg_integer() | nil,
          reported_tokens: non_neg_integer() | nil,
          estimation_method: :estimated | :reported | :unknown
        }
  @type turn_limit_reached :: %__MODULE__.TurnLimitReached{
          current: non_neg_integer(),
          limit: pos_integer()
        }
  @type error_kind ::
          :auth_failed
          | :rate_limited
          | :usage_limit_reached
          | :overloaded
          | :timeout
          | :unreachable
          | :invalid_model
          | :context_transition_required
          | :request_admission_refused
          | :provider_error
          | :tool_error
          | :internal_error
          | :unknown

  @type error :: %__MODULE__.Error{
          message: String.t(),
          kind: error_kind(),
          provider: String.t() | nil
        }

  defmodule AgentStart do
    @moduledoc false
    defstruct []
    @type t :: %__MODULE__{}
  end

  defmodule AgentEnd do
    @moduledoc false
    defstruct usage: nil, outcome: nil
    @type t :: %__MODULE__{usage: MingaAgent.Event.token_usage() | nil, outcome: term()}
  end

  defmodule TextDelta do
    @moduledoc false
    @enforce_keys [:delta]
    defstruct [:delta]
    @type t :: %__MODULE__{delta: String.t()}
  end

  defmodule RetryScheduled do
    @moduledoc false
    @enforce_keys [:attempt, :delay_ms, :reason]
    defstruct [:attempt, :delay_ms, :reason]

    @type t :: %__MODULE__{
            attempt: pos_integer(),
            delay_ms: non_neg_integer(),
            reason: String.t()
          }
  end

  defmodule ThinkingDelta do
    @moduledoc false
    @enforce_keys [:delta]
    defstruct [:delta]
    @type t :: %__MODULE__{delta: String.t()}
  end

  defmodule ToolStart do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name]
    defstruct [:tool_call_id, :name, :invocation_key, :entry_id, args: %{}, execution: :running]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            args: map(),
            invocation_key: term(),
            entry_id: pos_integer() | nil,
            execution: :waiting | :running
          }
  end

  defmodule ToolExecuting do
    @moduledoc false
    @enforce_keys [:invocation_key, :monotonic_ms, :unix_ms]
    defstruct [:invocation_key, :monotonic_ms, :unix_ms]

    @type t :: %__MODULE__{
            invocation_key: {String.t(), String.t(), String.t()},
            monotonic_ms: integer(),
            unix_ms: non_neg_integer()
          }
  end

  defmodule ToolUpdate do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name]
    defstruct [:tool_call_id, :name, partial_result: ""]
    @type t :: %__MODULE__{tool_call_id: String.t(), name: String.t(), partial_result: String.t()}
  end

  defmodule ToolWaitingForSave do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :path, :buffer]
    defstruct [:tool_call_id, :name, :path, :buffer]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            path: String.t(),
            buffer: pid()
          }
  end

  defmodule ToolEnd do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :outcome]
    defstruct [
      :tool_call_id,
      :name,
      :outcome,
      :reason,
      :output,
      :invocation_key,
      result: "",
      is_error: false
    ]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            invocation_key: term(),
            outcome: :complete | :error | :denied | :cancelled,
            reason: atom() | nil,
            result: String.t(),
            output: term(),
            is_error: boolean()
          }
  end

  defmodule ToolApproval do
    @moduledoc false
    @enforce_keys [:tool_call_id, :name, :reply_to]
    defstruct [:tool_call_id, :name, :reply_to, :working_directory, :preview, args: %{}]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            name: String.t(),
            args: map(),
            reply_to: pid(),
            working_directory: String.t() | nil,
            preview: term()
          }
  end

  defmodule QuestionRequest do
    @moduledoc false
    @enforce_keys [:tool_call_id, :question, :reply_to]
    defstruct [:tool_call_id, :question, :reply_to]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            question: map() | struct(),
            reply_to: pid()
          }
  end

  defmodule ToolFileChanged do
    @moduledoc false
    @enforce_keys [:tool_call_id, :path, :before_content, :after_content]
    defstruct [:tool_call_id, :path, :before_content, :after_content]

    @type t :: %__MODULE__{
            tool_call_id: String.t(),
            path: String.t(),
            before_content: String.t() | :absent,
            after_content: String.t() | :absent
          }
  end

  defmodule SystemMessage do
    @moduledoc false
    @enforce_keys [:message]
    defstruct [:message, level: :info]
    @type t :: %__MODULE__{message: String.t(), level: atom()}
  end

  defmodule ContextUsage do
    @moduledoc false
    @enforce_keys [:estimated_tokens]
    defstruct [:estimated_tokens, :context_limit, :reported_tokens, estimation_method: :estimated]

    @type t :: %__MODULE__{
            estimated_tokens: non_neg_integer(),
            context_limit: non_neg_integer() | nil,
            reported_tokens: non_neg_integer() | nil,
            estimation_method: :estimated | :reported | :unknown
          }
  end

  defmodule TurnLimitReached do
    @moduledoc false
    @enforce_keys [:current, :limit]
    defstruct [:current, :limit]
    @type t :: %__MODULE__{current: non_neg_integer(), limit: pos_integer()}
  end

  defmodule Error do
    @moduledoc false

    @type kind ::
            :auth_failed
            | :rate_limited
            | :usage_limit_reached
            | :overloaded
            | :timeout
            | :unreachable
            | :invalid_model
            | :context_transition_required
            | :request_admission_refused
            | :provider_error
            | :tool_error
            | :internal_error
            | :unknown

    @enforce_keys [:message]
    defstruct [:message, kind: :unknown, provider: nil, recovery: nil, usage_limit: nil]

    @type recovery :: :choose_model | nil

    @type t :: %__MODULE__{
            message: String.t(),
            kind: kind(),
            provider: String.t() | nil,
            recovery: recovery(),
            usage_limit: term()
          }
  end
end
