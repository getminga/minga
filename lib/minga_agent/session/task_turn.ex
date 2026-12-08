defmodule MingaAgent.Session.TaskTurn do
  @moduledoc """
  A bounded observation of one admitted task request, never a later turn.

  A request that stops between tool rounds so the conversation can be compacted is resumed by a continuation request; the observation follows that request (`follow/2`) and still reports under the request it was admitted with.
  """

  alias MingaAgent.Event.ToolEnd
  alias MingaAgent.Tool.Output
  alias MingaAgent.TurnUsage
  alias MingaAgent.WorkingFolder

  @limit 16_384
  @max_checks 32
  @max_touched_files 128
  @no_checks %{passed: 0, failed: 0, observations: []}

  @type target ::
          {pid(), String.t(), WorkingFolder.launch_selection()}
          | {:mcp, pid(), String.t()}
  @type kind :: :task | :mcp
  @type tool_result :: %{name: String.t(), outcome: atom(), result: String.t()}
  @type checks :: %{
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          observations: [%{outcome: atom(), exit_code: integer() | nil}]
        }
  @type mcp_usage :: %{
          model: String.t() | nil,
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_creation_tokens: non_neg_integer(),
          latency_ms: non_neg_integer()
        }
  @type mcp_telemetry :: %{
          touched_files: [String.t()],
          usage: mcp_usage()
        }
  @type result ::
          {:done, String.t(), [tool_result()], checks(), boolean()}
          | {:failed | :stopped, String.t(), boolean()}
  @type t :: %__MODULE__{
          kind: kind(),
          recipient: pid(),
          handle: String.t(),
          request_id: String.t(),
          started_at_ms: integer(),
          following: String.t() | nil,
          bytes: non_neg_integer(),
          chunks: [String.t()],
          tools: [tool_result()],
          checks: checks(),
          touched_files: [String.t()],
          usage: TurnUsage.t() | nil,
          truncated: boolean()
        }
  @enforce_keys [:kind, :recipient, :handle, :request_id, :started_at_ms]
  defstruct @enforce_keys ++
              [
                following: nil,
                bytes: 0,
                chunks: [],
                tools: [],
                checks: @no_checks,
                touched_files: [],
                usage: nil,
                truncated: false
              ]

  @doc "Records acceptance of a task or MCP turn and notifies its recipient."
  @spec accepted(target(), String.t()) :: t()
  def accepted({:mcp, recipient, handle}, request_id) do
    send(recipient, {:mcp_turn_accepted, self(), handle, request_id})

    %__MODULE__{
      kind: :mcp,
      recipient: recipient,
      handle: handle,
      request_id: request_id,
      started_at_ms: System.monotonic_time(:millisecond)
    }
  end

  def accepted({recipient, handle, _launch}, request_id) do
    send(recipient, {:task_turn_accepted, self(), handle, request_id})

    %__MODULE__{
      kind: :task,
      recipient: recipient,
      handle: handle,
      request_id: request_id,
      started_at_ms: System.monotonic_time(:millisecond)
    }
  end

  @doc "Follows the continuation request that resumes this task's request after a compaction."
  @spec follow(t(), String.t()) :: t()
  def follow(%__MODULE__{} = turn, request_id) when is_binary(request_id),
    do: %{turn | following: request_id}

  @doc "Whether `request_id` is the admitted request or the continuation it follows."
  @spec observes?(t(), String.t()) :: boolean()
  def observes?(%__MODULE__{request_id: id, following: following}, request_id),
    do: request_id == id or request_id == following

  @spec append(t(), binary()) :: t()
  def append(%__MODULE__{truncated: true} = turn, _delta), do: turn
  def append(%__MODULE__{} = turn, ""), do: turn

  def append(%__MODULE__{} = turn, delta) do
    {text, truncated} = clip(delta, @limit - turn.bytes)

    %{
      turn
      | chunks: [text | turn.chunks],
        bytes: turn.bytes + byte_size(text),
        truncated: truncated
    }
  end

  @doc "Keeps a tool owner's terminal result distinct from text written by the model."
  @spec observe_tool(t(), ToolEnd.t()) :: t()
  def observe_tool(%__MODULE__{} = turn, %ToolEnd{} = event) do
    turn
    |> observe_check(event)
    |> retain_tool_text(event.name, event.outcome, event.result)
  end

  @spec observe_check(t(), ToolEnd.t()) :: t()
  defp observe_check(
         %{checks: checks} = turn,
         %ToolEnd{name: "shell", output: %Output{job_verdict: {outcome, code}}}
       ) do
    bucket = if outcome == :completed and code == 0, do: :passed, else: :failed

    observations =
      if checks.passed + checks.failed < @max_checks,
        do: [%{outcome: outcome, exit_code: code} | checks.observations],
        else: checks.observations

    checks = checks |> Map.update!(bucket, &(&1 + 1)) |> Map.put(:observations, observations)
    %{turn | checks: checks}
  end

  defp observe_check(turn, _event), do: turn

  @spec retain_tool_text(t(), String.t(), atom(), String.t()) :: t()
  defp retain_tool_text(%{truncated: true} = turn, _name, _outcome, _result), do: turn

  defp retain_tool_text(turn, name, outcome, result) do
    # Charge metadata too, so many small or empty tool results cannot evade the bound.
    overhead = byte_size(name) + 32
    remaining = @limit - turn.bytes - overhead

    if remaining < 0 do
      %{turn | truncated: true}
    else
      {text, truncated} = clip(result, remaining)
      tool = %{name: name, outcome: outcome, result: text}

      %{
        turn
        | tools: [tool | turn.tools],
          bytes: turn.bytes + overhead + byte_size(text),
          truncated: truncated
      }
    end
  end

  @doc "Records a workspace file path touched during this turn, bounded and deduplicated."
  @spec record_touched_file(t(), String.t()) :: t()
  def record_touched_file(%__MODULE__{touched_files: files} = turn, path) when is_binary(path) do
    if path in files or length(files) >= @max_touched_files do
      turn
    else
      %{turn | touched_files: [path | files]}
    end
  end

  @doc "Accumulates provider token usage reported during this turn."
  @spec add_usage(t(), TurnUsage.t() | nil) :: t()
  def add_usage(%__MODULE__{} = turn, nil), do: turn
  def add_usage(%__MODULE__{usage: nil} = turn, %TurnUsage{} = usage), do: %{turn | usage: usage}

  def add_usage(%__MODULE__{usage: current} = turn, %TurnUsage{} = usage),
    do: %{turn | usage: TurnUsage.add(current, usage)}

  @doc "Settles the task or MCP turn and sends the terminal receipt to its recipient."
  @spec settle(t(), :done | :failed | :stopped, String.t() | nil, String.t() | nil) :: :ok
  def settle(%__MODULE__{} = turn, state, reason, model \\ nil) do
    result =
      if state == :done do
        checks = Map.update!(turn.checks, :observations, &Enum.reverse/1)

        {:done, turn.chunks |> Enum.reverse() |> IO.iodata_to_binary(), Enum.reverse(turn.tools),
         checks, turn.truncated}
      else
        failure(state, reason)
      end

    case turn.kind do
      :task ->
        send(turn.recipient, {:task_turn_completed, self(), turn.handle, turn.request_id, result})

      :mcp ->
        usage = turn.usage || TurnUsage.new()
        latency_ms = max(System.monotonic_time(:millisecond) - turn.started_at_ms, 0)

        telemetry = %{
          touched_files: Enum.reverse(turn.touched_files),
          usage: %{
            model: model,
            input_tokens: usage.input,
            output_tokens: usage.output,
            cache_read_tokens: usage.cache_read,
            cache_creation_tokens: usage.cache_write,
            latency_ms: latency_ms
          }
        }

        send(
          turn.recipient,
          {:mcp_turn_completed, self(), turn.handle, turn.request_id, result, telemetry}
        )
    end

    :ok
  end

  @spec failure(:failed | :stopped, String.t()) :: result()
  def failure(state, reason) do
    {text, truncated} = clip(reason, @limit)
    {state, text, truncated}
  end

  @spec clip(binary(), non_neg_integer()) :: {String.t(), boolean()}
  defp clip(text, limit) do
    # Limit before repairing provider bytes, then limit again if replacement characters grew it.
    prefix = if byte_size(text) > limit, do: String.byte_slice(text, 0, limit), else: text
    valid = if String.valid?(prefix), do: prefix, else: String.replace_invalid(prefix)
    kept = if byte_size(valid) > limit, do: String.byte_slice(valid, 0, limit), else: valid
    truncated = byte_size(text) > limit or byte_size(valid) > limit

    {if(:binary.referenced_byte_size(kept) > @limit, do: :binary.copy(kept), else: kept),
     truncated}
  end
end
