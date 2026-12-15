defmodule MingaAgent.Session.ChildLedger do
  @moduledoc """
  The parent Session's authority for its child agents: their identity, status, latest result and the notice it owes the parent agent.

  The Session is the only writer. Runners (`MingaAgent.Subagent.Runner`) drive the child sessions and report back; the ledger decides what those reports mean. At most 32 children run at once; extra children and follow-ups wait in admission order for a slot. At most 128 records are retained, and admission evicts the oldest record that ended and owes no notice; the caller ends the session an evicted record held.

  Children live only as long as their processes, so the ledger is not saved with the conversation.

  Every function is pure. The caller passes the current time.
  """

  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Subagent.AgentType

  @max_running 32
  @max_retained 128

  @typedoc "One task to admit."
  @type spec :: %{
          required(:agent) => AgentType.t(),
          required(:task) => String.t(),
          required(:context) => String.t(),
          optional(:call) => MingaAgent.Tool.Invocation.key() | nil,
          optional(:host) => :auto | :local | {:remote, String.t()},
          optional(:platform) => :any | :linux | :macos,
          optional(:worktree) => boolean() | nil
        }

  @typedoc "Why admission was refused."
  @type limit_error :: {:child_limit, :retained, pos_integer()}

  @type t :: %__MODULE__{
          records: %{Record.id() => {pos_integer(), Record.t()}},
          next_seq: pos_integer()
        }

  defstruct records: %{}, next_seq: 1

  @doc "Returns an empty ledger."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns the per-session limit on running children."
  @spec max_running() :: pos_integer()
  def max_running, do: @max_running

  @doc "Returns the per-session limit on retained records."
  @spec max_retained() :: pos_integer()
  def max_retained, do: @max_retained

  @doc """
  Admits every task as a queued child, or none of them.

  Refuses with `{:child_limit, :retained, 128}` when the batch does not fit after evicting finished records.
  """
  @spec admit(t(), [spec(), ...], DateTime.t()) ::
          {:ok, [Record.t()], t()} | {:error, limit_error()}
  def admit(%__MODULE__{} = ledger, [_ | _] = specs, %DateTime{} = now) do
    with {:ok, ledger} <- make_room(ledger, length(specs)) do
      {records, ledger} =
        Enum.map_reduce(specs, ledger, fn spec, acc ->
          seq = acc.next_seq

          record =
            Record.admit(
              child_id(seq),
              spec.agent,
              spec.task,
              spec.context,
              Map.get(spec, :call),
              now,
              host: Map.get(spec, :host, :auto),
              platform: Map.get(spec, :platform, :any),
              worktree: Map.get(spec, :worktree),
              run_seq: seq
            )

          {record,
           %{acc | records: Map.put(acc.records, record.id, {seq, record}), next_seq: seq + 1}}
        end)

      {:ok, records, ledger}
    end
  end

  @doc """
  Moves queued children into free running slots, oldest first.

  Returns each started record with the follow-up prompt it was queued with, or nil for a child that has not run yet.
  """
  @spec start_ready(t()) :: {[{Record.t(), String.t() | nil}], t()}
  def start_ready(%__MODULE__{} = ledger) do
    free = max(@max_running - running_count(ledger), 0)

    ledger
    |> ordered()
    |> Enum.filter(fn {_seq, record} -> record.status == :queued end)
    |> Enum.take_while(fn {_seq, record} -> is_pid(record.runner) end)
    |> Enum.take(free)
    |> Enum.map_reduce(ledger, fn {seq, record}, acc ->
      {prompt, running} = Record.run(record)
      {{running, prompt}, put(acc, seq, running)}
    end)
  end

  @doc "Binds the runner process that drives a queued child without an existing runner, refusing duplicate runner pids."
  @spec bind_runner(t(), Record.id(), pid()) :: t()
  def bind_runner(%__MODULE__{} = ledger, id, runner) when is_binary(id) and is_pid(runner) do
    if runner_bound?(ledger, runner),
      do: ledger,
      else: update(ledger, id, &Record.bind_runner(&1, runner))
  end

  @doc "Records the session a child's runner started. Reports from any other runner or ended records are ignored."
  @spec attach(t(), Record.id(), pid(), String.t(), String.t() | nil, map()) :: t()
  def attach(%__MODULE__{} = ledger, id, runner, session_id, model, meta \\ %{}) do
    update(ledger, id, fn
      %Record{status: status, runner: ^runner} = record when status in [:queued, :running] ->
        Record.attach(record, runner, session_id, model, meta)

      record ->
        record
    end)
  end

  @doc "Applies a runner's report that the running child's current request ended when runner and run sequence match. Other statuses, runners, or stale sequences are ignored."
  @spec settle(
          t(),
          Record.id(),
          pid(),
          pos_integer(),
          Record.outcome(),
          String.t(),
          DateTime.t()
        ) :: t()
  def settle(%__MODULE__{} = ledger, id, runner, rep_seq, outcome, output, now)
      when is_integer(rep_seq) and rep_seq >= 1 do
    case Map.fetch(ledger.records, id) do
      {:ok, {^rep_seq, %Record{status: :running, runner: ^runner, run_seq: ^rep_seq} = record}} ->
        put(ledger, rep_seq, Record.settle(record, outcome, output, now))

      _stale_or_missing ->
        ledger
    end
  end

  @doc "Ends a queued child whose runner could not start."
  @spec fail_start(t(), Record.id(), String.t(), DateTime.t()) :: t()
  def fail_start(%__MODULE__{} = ledger, id, message, now) do
    update(ledger, id, fn
      %Record{status: :queued, runner: nil} = record ->
        Record.settle(record, :failed, message, now)

      record ->
        record
    end)
  end

  @doc """
  Records that a runner exited. A child it was still driving ends failed, and its session is gone.
  """
  @spec runner_down(t(), pid() | nil, term(), DateTime.t()) :: t()
  def runner_down(%__MODULE__{} = ledger, nil, _reason, _now), do: ledger

  def runner_down(%__MODULE__{} = ledger, runner, reason, now) when is_pid(runner) do
    records =
      Map.new(ledger.records, fn
        {id, {seq, %Record{runner: ^runner} = record}} ->
          settled = Record.settle(record, :failed, runner_down_message(reason), now)
          {id, {seq, %{settled | runner: nil}}}

        entry ->
          entry
      end)

    %{ledger | records: records}
  end

  @doc """
  Cancels a queued child before it starts running, clearing any bound runner reference. Running and ended children are unchanged.
  """
  @spec cancel_queued(t(), Record.id(), DateTime.t()) :: {:ok, t()} | {:error, :not_queued}
  def cancel_queued(%__MODULE__{} = ledger, id, now) do
    case Map.fetch(ledger.records, id) do
      {:ok, {seq, %Record{status: :queued} = record}} ->
        message =
          if is_pid(record.runner),
            do: "Stopped before the follow-up ran.",
            else: "Stopped before it started."

        settled = %{Record.settle(record, :cancelled, message, now) | runner: nil}
        {:ok, put(ledger, seq, settled)}

      _other ->
        {:error, :not_queued}
    end
  end

  @doc """
  Queues a follow-up at the tail of the FIFO queue for an ended child whose session is still open.
  """
  @spec follow_up(t(), Record.id(), String.t()) ::
          {:ok, t()} | {:error, :child_not_found | :child_busy | :child_session_gone}
  def follow_up(%__MODULE__{} = ledger, id, prompt) when is_binary(prompt) do
    case Map.fetch(ledger.records, id) do
      {:ok, {_seq, %Record{status: {:ended, _outcome}, runner: runner} = record}}
      when is_pid(runner) ->
        seq = ledger.next_seq
        {:ok, %{put(ledger, seq, Record.follow_up(record, prompt, seq)) | next_seq: seq + 1}}

      {:ok, {_seq, %Record{status: {:ended, _outcome}}}} ->
        {:error, :child_session_gone}

      {:ok, {_seq, %Record{}}} ->
        {:error, :child_busy}

      :error ->
        {:error, :child_not_found}
    end
  end

  @doc "Returns records that owe a pending notice to the parent, oldest queue order first."
  @spec pending_notices(t()) :: [Record.t()]
  def pending_notices(%__MODULE__{} = ledger),
    do: ledger |> list() |> Enum.filter(&Record.pending_notice?/1)

  @doc "Marks the notices of the given records delivered. Unknown ids are ignored."
  @spec mark_notices_delivered(t(), [Record.id()]) :: t()
  def mark_notices_delivered(%__MODULE__{} = ledger, ids) when is_list(ids),
    do: Enum.reduce(ids, ledger, fn id, acc -> update(acc, id, &Record.deliver_notice/1) end)

  @doc "Fetches one record by id."
  @spec fetch(t(), Record.id()) :: {:ok, Record.t()} | {:error, :child_not_found}
  def fetch(%__MODULE__{} = ledger, id) when is_binary(id) do
    case Map.fetch(ledger.records, id) do
      {:ok, {_seq, record}} -> {:ok, record}
      :error -> {:error, :child_not_found}
    end
  end

  def fetch(%__MODULE__{}, _id), do: {:error, :child_not_found}

  @doc "Returns every retained record, oldest admission first."
  @spec list(t()) :: [Record.t()]
  def list(%__MODULE__{} = ledger), do: ledger |> ordered() |> Enum.map(&elem(&1, 1))

  @doc "Returns the runner pids of every child whose session may still be open."
  @spec runners(t()) :: [pid()]
  def runners(%__MODULE__{} = ledger) do
    for {_id, {_seq, %Record{runner: runner}}} <- ledger.records, is_pid(runner), do: runner
  end

  @doc "Returns the number of running children."
  @spec running_count(t()) :: non_neg_integer()
  def running_count(%__MODULE__{} = ledger),
    do: Enum.count(ledger.records, fn {_id, {_seq, record}} -> Record.running?(record) end)

  @spec ordered(t()) :: [{pos_integer(), Record.t()}]
  defp ordered(ledger), do: ledger.records |> Map.values() |> Enum.sort_by(&elem(&1, 0))

  @spec runner_bound?(t(), pid()) :: boolean()
  defp runner_bound?(ledger, runner) do
    Enum.any?(ledger.records, fn {_id, {_seq, %Record{runner: existing}}} ->
      existing == runner
    end)
  end

  @spec make_room(t(), pos_integer()) :: {:ok, t()} | {:error, limit_error()}
  defp make_room(%__MODULE__{records: records} = ledger, count)
       when map_size(records) + count <= @max_retained,
       do: {:ok, ledger}

  defp make_room(%__MODULE__{} = ledger, count) do
    excess = map_size(ledger.records) + count - @max_retained

    evictable =
      ledger
      |> ordered()
      |> Enum.filter(fn {_seq, record} -> Record.evictable?(record) end)

    if length(evictable) >= excess do
      ids = evictable |> Enum.take(excess) |> Enum.map(fn {_seq, record} -> record.id end)
      {:ok, %{ledger | records: Map.drop(ledger.records, ids)}}
    else
      {:error, {:child_limit, :retained, @max_retained}}
    end
  end

  @spec update(t(), Record.id(), (Record.t() -> Record.t())) :: t()
  defp update(ledger, id, fun) do
    case Map.fetch(ledger.records, id) do
      {:ok, {seq, record}} -> put(ledger, seq, fun.(record))
      :error -> ledger
    end
  end

  @spec put(t(), pos_integer(), Record.t()) :: t()
  defp put(ledger, seq, %Record{id: id} = record),
    do: %{ledger | records: Map.put(ledger.records, id, {seq, record})}

  @spec child_id(pos_integer()) :: Record.id()
  defp child_id(seq), do: "agent-" <> Integer.to_string(seq)

  @spec runner_down_message(term()) :: String.t()
  defp runner_down_message(:normal), do: "The child agent's session ended."
  defp runner_down_message(:shutdown), do: "The child agent's session ended."
  defp runner_down_message({:shutdown, _}), do: "The child agent's session ended."

  defp runner_down_message(reason),
    do: "The child agent stopped unexpectedly: #{inspect(reason, limit: 5)}"
end
