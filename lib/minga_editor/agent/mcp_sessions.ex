defmodule MingaEditor.Agent.MCPSessions do
  @moduledoc """
  Pure state owned by an Editor generation tracking MCP-owned warm agent sessions, their turn receipts, submission idempotency, and bounded waiters.

  Every transition is pure; `MingaEditor.Control.Sessions` performs process calls, monitors, and waiter notifications and installs the updated value into `MingaEditor.State.AgentConnection`.
  """

  alias MingaAgent.Session.TaskTurn
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.Tasks

  @max_sessions 32
  @max_waiters 64
  @max_settled_turns 128

  @type session_id :: String.t()
  @type turn_handle :: String.t()
  @type turn_state :: :starting | :working | :done | :failed | :cancelled

  @type session_entry :: %{
          session_id: session_id(),
          pid: pid() | nil,
          monitor: reference() | nil,
          label: String.t() | nil,
          model: String.t() | nil,
          thinking: String.t() | nil,
          status: :starting | :idle | :closed,
          active_turn: turn_handle() | nil,
          created_at_ms: integer()
        }

  @type usage_map :: %{
          model: String.t() | nil,
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_creation_tokens: non_neg_integer(),
          latency_ms: non_neg_integer() | nil
        }

  @type turn_record :: %{
          handle: turn_handle(),
          session_id: session_id(),
          session_pid: pid(),
          submission_id: String.t(),
          digest: binary(),
          request_id: String.t() | nil,
          model: String.t() | nil,
          state: turn_state(),
          submitted_at_ms: integer(),
          result: String.t() | nil,
          truncated: boolean(),
          observed_tools: [map()],
          observed_checks: [map()],
          touched_files: [String.t()],
          usage: usage_map()
        }

  @type turn_waiter :: %{
          ref: reference(),
          turn_handle: turn_handle(),
          pid: pid(),
          monitor: reference()
        }

  @type start_waiter :: %{
          ref: reference(),
          session_id: session_id(),
          pid: pid(),
          monitor: reference()
        }

  @type pending_request ::
          %{
            kind: :prompt,
            request_id: :gen_server.request_id(),
            session_id: session_id(),
            turn_handle: turn_handle()
          }
          | %{
              kind: :cancel,
              request_id: :gen_server.request_id(),
              session_id: session_id(),
              turn_handle: turn_handle(),
              waiter_ref: reference(),
              waiter_pid: pid() | nil,
              waiter_monitor: reference() | nil
            }
          | %{
              kind: :clear,
              request_id: :gen_server.request_id(),
              session_id: session_id(),
              waiter_ref: reference(),
              waiter_pid: pid() | nil,
              waiter_monitor: reference() | nil
            }

  @type monitor_target ::
          {:turn_waiter, reference()}
          | {:start_waiter, reference()}
          | {:pending_request, reference()}

  @type t :: %__MODULE__{
          sessions: %{session_id() => session_entry()},
          by_pid: %{pid() => session_id()},
          turns: %{turn_handle() => turn_record()},
          by_submission: %{String.t() => turn_handle()},
          settled_turns: :queue.queue(turn_handle()) | nil,
          turn_waiters: %{reference() => turn_waiter()},
          start_waiters: %{reference() => start_waiter()},
          pending_requests: %{reference() => pending_request()},
          by_monitor: %{reference() => monitor_target()}
        }

  defstruct sessions: %{},
            by_pid: %{},
            turns: %{},
            by_submission: %{},
            settled_turns: nil,
            turn_waiters: %{},
            start_waiters: %{},
            pending_requests: %{},
            by_monitor: %{}

  @doc "Maximum concurrent MCP-owned sessions permitted per editor generation."
  @spec max_sessions() :: pos_integer()
  def max_sessions, do: @max_sessions

  @doc "Maximum concurrent MCP turn waiters permitted per editor generation."
  @spec max_waiters() :: pos_integer()
  def max_waiters, do: @max_waiters

  @doc "Returns true when `session_id` is currently owned by the MCP server."
  @spec owned?(t(), session_id()) :: boolean()
  def owned?(%__MODULE__{sessions: sessions}, session_id),
    do: Map.has_key?(sessions, session_id)

  @doc "Returns the number of active or starting MCP-owned sessions."
  @spec session_count(t()) :: non_neg_integer()
  def session_count(%__MODULE__{sessions: sessions}), do: map_size(sessions)

  @doc "Returns the number of active turn waiters."
  @spec waiter_count(t()) :: non_neg_integer()
  def waiter_count(%__MODULE__{turn_waiters: waiters}), do: map_size(waiters)

  @doc "Checks whether a new MCP session can be started."
  @spec check_session_capacity(t()) :: :ok | {:error, :session_capacity}
  def check_session_capacity(%__MODULE__{sessions: sessions}) do
    if map_size(sessions) >= @max_sessions, do: {:error, :session_capacity}, else: :ok
  end

  @doc "Checks whether another turn waiter can be registered."
  @spec check_waiter_capacity(t()) :: :ok | {:error, :waiter_capacity}
  def check_waiter_capacity(%__MODULE__{turn_waiters: waiters}) do
    if map_size(waiters) >= @max_waiters, do: {:error, :waiter_capacity}, else: :ok
  end

  @doc "Registers a newly started MCP session awaiting its `Session` process bind."
  @spec register_starting(t(), session_id(), keyword(), start_waiter()) :: t()
  def register_starting(%__MODULE__{} = mcp, session_id, opts, waiter) do
    entry = %{
      session_id: session_id,
      pid: nil,
      monitor: nil,
      label: Keyword.get(opts, :label),
      model: Keyword.get(opts, :model),
      thinking: Keyword.get(opts, :thinking),
      status: :starting,
      active_turn: nil,
      created_at_ms: Keyword.fetch!(opts, :now_ms)
    }

    %{
      mcp
      | sessions: Map.put(mcp.sessions, session_id, entry),
        start_waiters: Map.put(mcp.start_waiters, waiter.ref, waiter),
        by_monitor: Map.put(mcp.by_monitor, waiter.monitor, {:start_waiter, waiter.ref})
    }
  end

  @doc "Binds the started `Session` pid to its MCP session entry and pops its start waiter."
  @spec bind_session(t(), session_id(), pid(), reference(), String.t() | nil, String.t() | nil) ::
          {t(), start_waiter() | nil, session_entry() | nil}
  def bind_session(%__MODULE__{} = mcp, session_id, pid, monitor, model, thinking) do
    case Map.fetch(mcp.sessions, session_id) do
      {:ok, entry} ->
        updated = %{
          entry
          | pid: pid,
            monitor: monitor,
            status: :idle,
            model: model || entry.model,
            thinking: thinking || entry.thinking
        }

        {waiter, start_waiters, by_monitor} =
          pop_start_waiter_for_session(mcp.start_waiters, mcp.by_monitor, session_id)

        next = %{
          mcp
          | sessions: Map.put(mcp.sessions, session_id, updated),
            by_pid: Map.put(mcp.by_pid, pid, session_id),
            start_waiters: start_waiters,
            by_monitor: by_monitor
        }

        {next, waiter, updated}

      :error ->
        {mcp, nil, nil}
    end
  end

  @doc "Updates resolved model or thinking metadata on an MCP session."
  @spec update_session_metadata(t(), pid(), String.t() | nil, String.t() | nil) :: t()
  def update_session_metadata(%__MODULE__{} = mcp, pid, model, thinking) when is_pid(pid) do
    case Map.fetch(mcp.by_pid, pid) do
      {:ok, session_id} ->
        case Map.fetch(mcp.sessions, session_id) do
          {:ok, entry} ->
            updated = %{
              entry
              | model: model || entry.model,
                thinking: thinking || entry.thinking
            }

            %{mcp | sessions: Map.put(mcp.sessions, session_id, updated)}

          :error ->
            mcp
        end

      :error ->
        mcp
    end
  end

  @doc "Marks a starting session failed and pops its start waiter if present."
  @spec fail_start(t(), session_id()) :: {t(), start_waiter() | nil}
  def fail_start(%__MODULE__{} = mcp, session_id) do
    {waiter, start_waiters, by_monitor} =
      pop_start_waiter_for_session(mcp.start_waiters, mcp.by_monitor, session_id)

    next = %{
      mcp
      | sessions: Map.delete(mcp.sessions, session_id),
        start_waiters: start_waiters,
        by_monitor: by_monitor
    }

    {next, waiter}
  end

  @doc "Cancels a start waiter by reference."
  @spec pop_start_waiter(t(), reference()) :: {start_waiter() | nil, t()}
  def pop_start_waiter(%__MODULE__{} = mcp, ref) do
    {waiter, start_waiters} = Map.pop(mcp.start_waiters, ref)
    by_monitor = delete_waiter_monitor(mcp.by_monitor, waiter)
    {waiter, %{mcp | start_waiters: start_waiters, by_monitor: by_monitor}}
  end

  @doc "Fetches an MCP session entry by ID."
  @spec fetch_session(t(), session_id()) :: {:ok, session_entry()} | :error
  def fetch_session(%__MODULE__{sessions: sessions}, session_id),
    do: Map.fetch(sessions, session_id)

  @doc "Fetches an MCP session ID by its `Session` pid."
  @spec session_id_for_pid(t(), pid()) :: {:ok, session_id()} | :error
  def session_id_for_pid(%__MODULE__{by_pid: by_pid}, pid), do: Map.fetch(by_pid, pid)

  @doc "Checks submission idempotency for `send_prompt`."
  @spec check_submission(t(), String.t(), session_id(), String.t()) ::
          {:existing, turn_record()} | :new | {:error, :submission_conflict}
  def check_submission(%__MODULE__{} = mcp, submission_id, session_id, prompt) do
    digest = submission_digest(session_id, prompt)

    case Map.fetch(mcp.by_submission, submission_id) do
      {:ok, handle} ->
        case Map.fetch(mcp.turns, handle) do
          {:ok, %{digest: ^digest} = turn} -> {:existing, turn}
          _conflict -> {:error, :submission_conflict}
        end

      :error ->
        :new
    end
  end

  @doc "Records a newly submitted MCP turn in `:starting` state."
  @spec start_turn(t(), session_entry(), String.t(), String.t(), String.t(), integer()) ::
          {t(), turn_record()}
  def start_turn(%__MODULE__{} = mcp, session_entry, turn_handle, prompt, submission_id, now_ms) do
    record = %{
      handle: turn_handle,
      session_id: session_entry.session_id,
      session_pid: session_entry.pid,
      submission_id: submission_id,
      digest: submission_digest(session_entry.session_id, prompt),
      request_id: nil,
      model: session_entry.model,
      state: :starting,
      submitted_at_ms: now_ms,
      result: nil,
      truncated: false,
      observed_tools: [],
      observed_checks: [],
      touched_files: [],
      usage: empty_usage(session_entry.model)
    }

    updated_session = %{session_entry | active_turn: turn_handle}

    next = %{
      mcp
      | sessions: Map.put(mcp.sessions, session_entry.session_id, updated_session),
        turns: Map.put(mcp.turns, turn_handle, record),
        by_submission: Map.put(mcp.by_submission, submission_id, turn_handle)
    }

    {next, record}
  end

  @doc "Marks a turn as accepted by its `Session` and binds the provider request ID."
  @spec accept_turn(t(), pid(), turn_handle(), String.t()) :: t()
  def accept_turn(%__MODULE__{} = mcp, session_pid, turn_handle, request_id) do
    case Map.fetch(mcp.turns, turn_handle) do
      {:ok, %{session_pid: ^session_pid, state: :starting} = turn} ->
        updated = %{turn | request_id: request_id, state: :working}
        %{mcp | turns: Map.put(mcp.turns, turn_handle, updated)}

      _other ->
        mcp
    end
  end

  @doc "Settles an active turn from `TaskTurn` completion telemetry and pops any waiting callers."
  @spec complete_turn(
          t(),
          pid(),
          turn_handle(),
          TaskTurn.result(),
          TaskTurn.mcp_telemetry(),
          integer()
        ) :: {t(), turn_record() | nil, [turn_waiter()]}
  def complete_turn(%__MODULE__{} = mcp, session_pid, turn_handle, result, telemetry, now_ms) do
    case Map.fetch(mcp.turns, turn_handle) do
      {:ok, %{session_pid: ^session_pid, state: state} = turn}
      when state in [:starting, :working] ->
        settled = apply_turn_completion(turn, result, telemetry, now_ms)
        settle_and_pop_waiters(mcp, settled)

      _other ->
        {mcp, nil, []}
    end
  end

  @doc "Settles an active turn directly as failed or cancelled (e.g. admission refusal or crash)."
  @spec settle_turn_status(t(), turn_handle(), :failed | :cancelled, String.t(), integer()) ::
          {t(), turn_record() | nil, [turn_waiter()]}
  def settle_turn_status(%__MODULE__{} = mcp, turn_handle, status, message, now_ms)
      when status in [:failed, :cancelled] do
    case Map.fetch(mcp.turns, turn_handle) do
      {:ok, %{state: state} = turn} when state in [:starting, :working] ->
        latency_ms = max(now_ms - turn.submitted_at_ms, 0)

        settled = %{
          turn
          | state: status,
            result: message,
            usage: %{turn.usage | latency_ms: latency_ms}
        }

        settle_and_pop_waiters(mcp, settled)

      _other ->
        {mcp, nil, []}
    end
  end

  @doc "Fetches a turn record by handle."
  @spec fetch_turn(t(), turn_handle()) :: {:ok, turn_record()} | :error
  def fetch_turn(%__MODULE__{turns: turns}, turn_handle), do: Map.fetch(turns, turn_handle)

  @doc "Registers a turn waiter if capacity allows."
  @spec add_turn_waiter(t(), turn_waiter()) :: {:ok, t()} | {:error, :waiter_capacity}
  def add_turn_waiter(%__MODULE__{turn_waiters: waiters} = mcp, waiter) do
    if map_size(waiters) >= @max_waiters do
      {:error, :waiter_capacity}
    else
      {:ok,
       %{
         mcp
         | turn_waiters: Map.put(mcp.turn_waiters, waiter.ref, waiter),
           by_monitor: Map.put(mcp.by_monitor, waiter.monitor, {:turn_waiter, waiter.ref})
       }}
    end
  end

  @doc "Removes and returns a turn waiter by ref."
  @spec pop_turn_waiter(t(), reference()) :: {turn_waiter() | nil, t()}
  def pop_turn_waiter(%__MODULE__{} = mcp, ref) do
    {waiter, turn_waiters} = Map.pop(mcp.turn_waiters, ref)
    by_monitor = delete_waiter_monitor(mcp.by_monitor, waiter)
    {waiter, %{mcp | turn_waiters: turn_waiters, by_monitor: by_monitor}}
  end

  @doc "Removes and returns all turn waiters watching `turn_handle`."
  @spec pop_waiters_for_turn(t(), turn_handle()) :: {[turn_waiter()], t()}
  def pop_waiters_for_turn(%__MODULE__{turn_waiters: waiters} = mcp, turn_handle) do
    {matching, kept} =
      Enum.split_with(waiters, fn {_ref, waiter} -> waiter.turn_handle == turn_handle end)

    matched = Enum.map(matching, &elem(&1, 1))
    by_monitor = Map.drop(mcp.by_monitor, Enum.map(matched, & &1.monitor))
    {matched, %{mcp | turn_waiters: Map.new(kept), by_monitor: by_monitor}}
  end

  @doc "Returns true when a `cancel_turn` request is currently in flight for `turn_handle`."
  @spec cancelling?(t(), turn_handle()) :: boolean()
  def cancelling?(%__MODULE__{pending_requests: pending}, turn_handle) do
    Enum.any?(pending, fn {_key, req} ->
      req.kind == :cancel and req.turn_handle == turn_handle
    end)
  end

  @doc "Tracks an in-flight async `Session` GenServer request."
  @spec put_pending_request(t(), reference(), pending_request()) :: t()
  def put_pending_request(%__MODULE__{} = mcp, key, request) do
    by_monitor =
      case Map.get(request, :waiter_monitor) do
        monitor when is_reference(monitor) ->
          Map.put(mcp.by_monitor, monitor, {:pending_request, key})

        _other ->
          mcp.by_monitor
      end

    %{mcp | pending_requests: Map.put(mcp.pending_requests, key, request), by_monitor: by_monitor}
  end

  @doc "Removes a tracked async request."
  @spec delete_pending_request(t(), reference()) :: t()
  def delete_pending_request(%__MODULE__{} = mcp, key) do
    {removed, pending} = Map.pop(mcp.pending_requests, key)

    by_monitor =
      case removed do
        %{waiter_monitor: monitor} when is_reference(monitor) ->
          Map.delete(mcp.by_monitor, monitor)

        _other ->
          mcp.by_monitor
      end

    %{mcp | pending_requests: pending, by_monitor: by_monitor}
  end

  @doc "Removes an MCP session (e.g. on close or stop) and settles its active turn if any."
  @spec remove_session(t(), session_id(), :failed | :cancelled, String.t(), integer()) ::
          {t(), session_entry() | nil, turn_record() | nil, [turn_waiter()]}
  def remove_session(%__MODULE__{} = mcp, session_id, active_turn_status, reason, now_ms) do
    case Map.pop(mcp.sessions, session_id) do
      {nil, _sessions} ->
        {mcp, nil, nil, []}

      {entry, sessions} ->
        by_pid = if entry.pid, do: Map.delete(mcp.by_pid, entry.pid), else: mcp.by_pid

        {_waiter, start_waiters, by_monitor} =
          pop_start_waiter_for_session(mcp.start_waiters, mcp.by_monitor, session_id)

        mcp = %{
          mcp
          | sessions: sessions,
            by_pid: by_pid,
            start_waiters: start_waiters,
            by_monitor: by_monitor
        }

        {mcp, settled_turn, waiters} =
          if entry.active_turn do
            settle_turn_status(mcp, entry.active_turn, active_turn_status, reason, now_ms)
          else
            {mcp, nil, []}
          end

        {mcp, entry, settled_turn, waiters}
    end
  end

  @doc "Cleans up waiters or pending caller monitors when a monitored process goes down."
  @spec handle_monitor_down(t(), reference(), pid()) ::
          {:turn_waiter, t()} | {:start_waiter, t()} | {:pending_waiter, t()} | :unrelated
  def handle_monitor_down(%__MODULE__{} = mcp, monitor_ref, pid) do
    case Map.pop(mcp.by_monitor, monitor_ref) do
      {{:turn_waiter, waiter_ref}, by_monitor} ->
        case Map.pop(mcp.turn_waiters, waiter_ref) do
          {%{pid: ^pid}, turn_waiters} ->
            {:turn_waiter, %{mcp | turn_waiters: turn_waiters, by_monitor: by_monitor}}

          _other ->
            :unrelated
        end

      {{:start_waiter, waiter_ref}, by_monitor} ->
        case Map.pop(mcp.start_waiters, waiter_ref) do
          {%{pid: ^pid}, start_waiters} ->
            {:start_waiter, %{mcp | start_waiters: start_waiters, by_monitor: by_monitor}}

          _other ->
            :unrelated
        end

      {{:pending_request, req_key}, by_monitor} ->
        pending =
          case Map.fetch(mcp.pending_requests, req_key) do
            {:ok, %{waiter_pid: ^pid} = req} ->
              Map.put(mcp.pending_requests, req_key, %{req | waiter_pid: nil, waiter_monitor: nil})

            _other ->
              mcp.pending_requests
          end

        {:pending_waiter, %{mcp | pending_requests: pending, by_monitor: by_monitor}}

      {nil, _by_monitor} ->
        :unrelated
    end
  end

  @doc "Builds the structured MCP turn receipt JSON map."
  @spec format_receipt(turn_record(), Tasks.t(), integer()) :: map()
  def format_receipt(turn, %Tasks{} = tasks, now_ms) do
    {state_str, needs_you} = live_turn_state(turn, tasks, now_ms)

    %{
      "turn_handle" => turn.handle,
      "session_id" => turn.session_id,
      "state" => state_str,
      "result" => turn.result,
      "truncated" => turn.truncated,
      "observed_tools" => turn.observed_tools,
      "observed_checks" => turn.observed_checks,
      "touched_files" => turn.touched_files,
      "needs_you" => needs_you,
      "usage" => %{
        "model" => turn.usage.model || turn.model,
        "input_tokens" => turn.usage.input_tokens,
        "output_tokens" => turn.usage.output_tokens,
        "cache_read_tokens" => turn.usage.cache_read_tokens,
        "cache_creation_tokens" => turn.usage.cache_creation_tokens,
        "latency_ms" => turn.usage.latency_ms
      }
    }
  end

  @doc "Extracts structured `needs_you` metadata from a `Tasks.Entry`, or `nil`."
  @spec needs_you_payload(Tasks.Entry.t(), integer()) :: map() | nil
  def needs_you_payload(%Tasks.Entry{approval: %PendingApproval{}} = entry, now_ms) do
    reason = Tasks.Entry.reason(entry, now_ms) || "Tool approval required"

    summary =
      case Tasks.Entry.request(entry) do
        req when is_binary(req) and req != "" -> "#{reason}: #{req}"
        _other -> reason
      end

    %{"kind" => "approval", "summary" => summary}
  end

  def needs_you_payload(%Tasks.Entry{question: {_target, _question}} = entry, _now_ms) do
    summary = Tasks.Entry.request(entry) || "Session has a question"
    %{"kind" => "question", "summary" => summary}
  end

  def needs_you_payload(%Tasks.Entry{save_waits: [_ | _]} = entry, _now_ms) do
    summary = Tasks.Entry.save_wait_words(entry) || "Waiting for file save"
    %{"kind" => "save_wait", "summary" => summary}
  end

  def needs_you_payload(_entry, _now_ms), do: nil

  # ── Internal Helpers ─────────────────────────────────────────────────────────

  @spec live_turn_state(turn_record(), Tasks.t(), integer()) :: {String.t(), map() | nil}
  defp live_turn_state(%{state: state} = turn, tasks, now_ms)
       when state in [:starting, :working] do
    case Tasks.fetch(tasks, turn.session_pid) do
      {:ok, entry} ->
        if Tasks.Entry.state(entry) == :needs_you do
          {"needs_you", needs_you_payload(entry, now_ms)}
        else
          {Atom.to_string(state), nil}
        end

      :error ->
        {Atom.to_string(state), nil}
    end
  end

  defp live_turn_state(%{state: state}, _tasks, _now_ms), do: {Atom.to_string(state), nil}

  @spec apply_turn_completion(
          turn_record(),
          TaskTurn.result(),
          TaskTurn.mcp_telemetry(),
          integer()
        ) ::
          turn_record()
  defp apply_turn_completion(
         turn,
         {:done, text, tools, checks, truncated},
         %{touched_files: touched_files, usage: usage},
         _now_ms
       ) do
    %{
      turn
      | state: :done,
        result: text,
        truncated: truncated,
        observed_tools: format_tools(tools),
        observed_checks: format_checks(checks),
        touched_files: touched_files,
        usage: %{
          model: usage.model || turn.model,
          input_tokens: usage.input_tokens,
          output_tokens: usage.output_tokens,
          cache_read_tokens: usage.cache_read_tokens,
          cache_creation_tokens: usage.cache_creation_tokens,
          latency_ms: usage.latency_ms
        }
    }
  end

  defp apply_turn_completion(
         turn,
         {status, text, truncated},
         %{touched_files: touched_files, usage: usage},
         _now_ms
       ) do
    mapped_state = if status == :stopped, do: :cancelled, else: :failed

    %{
      turn
      | state: mapped_state,
        result: text,
        truncated: truncated,
        touched_files: touched_files,
        usage: %{
          model: usage.model || turn.model,
          input_tokens: usage.input_tokens,
          output_tokens: usage.output_tokens,
          cache_read_tokens: usage.cache_read_tokens,
          cache_creation_tokens: usage.cache_creation_tokens,
          latency_ms: usage.latency_ms
        }
    }
  end

  @spec format_tools([TaskTurn.tool_result()]) :: [map()]
  defp format_tools(tools) do
    Enum.map(tools, fn %{name: name, outcome: outcome, result: result} ->
      %{
        "name" => name,
        "outcome" => Atom.to_string(outcome),
        "result" => result
      }
    end)
  end

  @spec format_checks(TaskTurn.checks()) :: [map()]
  defp format_checks(%{observations: observations}) do
    Enum.map(observations, fn %{outcome: outcome, exit_code: code} ->
      %{
        "outcome" => Atom.to_string(outcome),
        "exit_code" => code
      }
    end)
  end

  @spec settle_and_pop_waiters(t(), turn_record()) :: {t(), turn_record(), [turn_waiter()]}
  defp settle_and_pop_waiters(mcp, settled) do
    turns = Map.put(mcp.turns, settled.handle, settled)
    sessions = clear_active_turn(mcp.sessions, settled.session_id, settled.handle)
    settled_queue = :queue.in(settled.handle, mcp.settled_turns || :queue.new())

    {turns, by_submission, settled_queue} =
      evict_settled_turns(turns, mcp.by_submission, settled_queue)

    mcp = %{
      mcp
      | turns: turns,
        sessions: sessions,
        by_submission: by_submission,
        settled_turns: settled_queue
    }

    {waiters, mcp} = pop_waiters_for_turn(mcp, settled.handle)
    {mcp, settled, waiters}
  end

  @spec clear_active_turn(%{session_id() => session_entry()}, session_id(), turn_handle()) ::
          %{session_id() => session_entry()}
  defp clear_active_turn(sessions, session_id, turn_handle) do
    case Map.fetch(sessions, session_id) do
      {:ok, %{active_turn: ^turn_handle} = entry} ->
        Map.put(sessions, session_id, %{entry | active_turn: nil})

      _other ->
        sessions
    end
  end

  @spec evict_settled_turns(
          %{turn_handle() => turn_record()},
          %{String.t() => turn_handle()},
          :queue.queue(turn_handle())
        ) ::
          {%{turn_handle() => turn_record()}, %{String.t() => turn_handle()},
           :queue.queue(turn_handle())}
  defp evict_settled_turns(turns, by_submission, queue) do
    if :queue.len(queue) > @max_settled_turns do
      {{:value, oldest}, kept} = :queue.out(queue)

      case Map.pop(turns, oldest) do
        {nil, remaining} ->
          {remaining, by_submission, kept}

        {expired, remaining} ->
          {remaining, Map.delete(by_submission, expired.submission_id), kept}
      end
    else
      {turns, by_submission, queue}
    end
  end

  @spec pop_start_waiter_for_session(
          %{reference() => start_waiter()},
          %{reference() => monitor_target()},
          session_id()
        ) ::
          {start_waiter() | nil, %{reference() => start_waiter()},
           %{reference() => monitor_target()}}
  defp pop_start_waiter_for_session(waiters, by_monitor, session_id) do
    case Enum.find(waiters, fn {_ref, waiter} -> waiter.session_id == session_id end) do
      {ref, waiter} ->
        {waiter, Map.delete(waiters, ref), Map.delete(by_monitor, waiter.monitor)}

      nil ->
        {nil, waiters, by_monitor}
    end
  end

  @spec delete_waiter_monitor(%{reference() => monitor_target()}, %{monitor: reference()} | nil) ::
          %{reference() => monitor_target()}
  defp delete_waiter_monitor(by_monitor, %{monitor: monitor}) when is_reference(monitor),
    do: Map.delete(by_monitor, monitor)

  defp delete_waiter_monitor(by_monitor, _waiter), do: by_monitor

  @spec submission_digest(session_id(), String.t()) :: binary()
  defp submission_digest(session_id, prompt) do
    :crypto.hash(:sha256, :erlang.term_to_binary({session_id, prompt}))
  end

  @spec empty_usage(String.t() | nil) :: usage_map()
  defp empty_usage(model) do
    %{
      model: model,
      input_tokens: 0,
      output_tokens: 0,
      cache_read_tokens: 0,
      cache_creation_tokens: 0,
      latency_ms: nil
    }
  end
end
