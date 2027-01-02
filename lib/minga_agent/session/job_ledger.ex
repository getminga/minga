defmodule MingaAgent.Session.JobLedger do
  @moduledoc """
  The Session's authority for shell job identity and status.

  Session is the only writer. It admits every job here before the JobOwner runs it, applies each terminal report the JobOwner sends, and marks running jobs interrupted when their JobOwner dies. The JobOwner supervises processes only; it never decides a job's identity or recorded status.

  The ledger is bounded. At most 8 jobs run at once, and at most 64 records are retained. Admission evicts the oldest ended record that owes no notice; when no record can be evicted, admission is refused with a typed limit instead of dropping a pending notice.

  The ledger is saved with the conversation snapshot through `encode/1` and `decode/1`. A saved ledger never holds a process, so a loaded ledger goes through `restore/2`, which marks former live work interrupted instead of claiming it still runs.

  Every function is pure. The caller passes the current time, so records carry wall-clock `DateTime` stamps.
  """

  alias MingaAgent.Session.JobLedger.Record
  alias MingaAgent.Tool.Output.Reference

  @max_running 8
  @max_retained 64
  @default_summary_ended 16
  @encoding_version 1

  @typedoc "Why the ledger refused an admission."
  @type limit_error ::
          {:job_limit, :session, pos_integer()}
          | {:job_limit, :retained, pos_integer()}
          | {:service_already_running, String.t()}

  @type t :: %__MODULE__{
          records: %{Record.id() => {pos_integer(), Record.t()}},
          next_seq: pos_integer()
        }

  defstruct records: %{}, next_seq: 1

  @doc "Returns an empty ledger."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Returns true for a ledger that never admitted a job."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{records: records, next_seq: 1}) when map_size(records) == 0, do: true
  def empty?(%__MODULE__{}), do: false

  @doc "Returns the per-session limit on running jobs."
  @spec max_running() :: pos_integer()
  def max_running, do: @max_running

  @doc "Returns the per-session limit on retained records."
  @spec max_retained() :: pos_integer()
  def max_retained, do: @max_retained

  @doc """
  Admits a job as running under the given JobOwner epoch and allocates its id.

  Refuses with `{:job_limit, :session, 8}` when the running limit is reached, and with `{:job_limit, :retained, 64}` when every retained record is still running or owes a notice.
  """
  @spec admit(t(), Record.spec(), Record.epoch(), DateTime.t()) ::
          {:ok, Record.t(), t()} | {:error, limit_error()}
  def admit(%__MODULE__{} = ledger, spec, epoch, %DateTime{} = now) do
    with :ok <- check_unique_running_service(ledger, spec),
         :ok <- check_running_limit(ledger),
         {:ok, ledger} <- make_room(ledger) do
      seq = ledger.next_seq
      record = Record.admit(job_id(seq), epoch, spec, now)

      {:ok, record,
       %{ledger | records: Map.put(ledger.records, record.id, {seq, record}), next_seq: seq + 1}}
    end
  end

  @doc "Returns whether a JobOwner report names a retained record of the same epoch."
  @spec current_report?(t(), Record.id(), Record.epoch()) :: boolean()
  def current_report?(%__MODULE__{} = ledger, id, epoch),
    do: match?({:ok, _entry}, fetch_report_entry(ledger, id, epoch))

  @doc """
  Applies a JobOwner's terminal report.

  The report is ignored when the job is unknown, was run by a different epoch, or has already ended.
  """
  @spec settle(
          t(),
          Record.id(),
          Record.epoch(),
          Record.outcome(),
          integer() | nil,
          Record.output(),
          DateTime.t()
        ) :: t()
  def settle(%__MODULE__{} = ledger, id, epoch, outcome, exit_code, output, now),
    do: update(ledger, id, epoch, &Record.settle(&1, outcome, exit_code, output, now))

  @doc "Moves a running foreground job to the background after its JobOwner reported it, so its end becomes a notice."
  @spec background(t(), Record.id(), Record.epoch()) :: t()
  def background(%__MODULE__{} = ledger, id, epoch),
    do: update(ledger, id, epoch, &Record.background/1)

  @doc "Records the outcome of a running service's readiness wait, as its JobOwner reported it."
  @spec readiness(t(), Record.id(), Record.epoch(), :ready | :timed_out) :: t()
  def readiness(%__MODULE__{} = ledger, id, epoch, outcome),
    do: update(ledger, id, epoch, &Record.readiness(&1, outcome))

  @doc "Returns the running service with this name, if any."
  @spec running_service(t(), String.t()) :: Record.t() | nil
  def running_service(%__MODULE__{} = ledger, name) when is_binary(name) do
    Enum.find_value(ledger.records, fn
      {_id, {_seq, %Record{name: ^name, status: :running} = record}} -> record
      _other -> nil
    end)
  end

  @doc "Returns the running jobs, oldest admission first."
  @spec running(t()) :: [Record.t()]
  def running(%__MODULE__{} = ledger), do: ledger |> list() |> Enum.filter(&Record.running?/1)

  @doc "Returns all running jobs, all unresolved failed/timed-out/crashed verification records (latest per command or service), plus the most recent `ended_limit` terminal or interrupted records, oldest admission first."
  @spec summary(t(), non_neg_integer()) :: [Record.t()]
  def summary(%__MODULE__{} = ledger, ended_limit \\ @default_summary_ended)
      when is_integer(ended_limit) and ended_limit >= 0 do
    entries =
      ledger.records
      |> Map.values()
      |> Enum.sort_by(fn {seq, _record} -> seq end)

    {active, ended} =
      Enum.split_with(entries, fn {_seq, record} -> Record.running?(record) end)

    unresolved_failed = unresolved_failed_entries(entries)

    recent_ended =
      if ended_limit == 0,
        do: [],
        else: Enum.take(ended, -ended_limit)

    (active ++ unresolved_failed ++ recent_ended)
    |> Enum.uniq_by(fn {seq, _record} -> seq end)
    |> Enum.sort_by(fn {seq, _record} -> seq end)
    |> Enum.map(fn {_seq, record} -> record end)
  end

  @doc "Returns true when any job command or service failed, timed out, or crashed without a later completed exit-0 verdict."
  @spec failed_verification?(t()) :: boolean()
  def failed_verification?(%__MODULE__{} = ledger) do
    ledger
    |> list()
    |> unresolved_failed_records()
    |> Kernel.!=(%{})
  end

  @doc "Returns a map from `{cwd, name_or_command}` key to its latest unresolved failed/timed-out/crashed record."
  @spec unresolved_failed_records([Record.t()]) :: %{{String.t(), String.t()} => Record.t()}
  def unresolved_failed_records(records) when is_list(records) do
    Enum.reduce(records, %{}, fn %Record{} = record, failed ->
      key = {record.cwd, record.name || record.command}

      case record.status do
        {:terminal, outcome, _code} when outcome in [:failed, :timeout, :crashed] ->
          Map.put(failed, key, record)

        {:terminal, :completed, 0} ->
          Map.delete(failed, key)

        _running_cancelled_or_interrupted ->
          failed
      end
    end)
  end

  @spec unresolved_failed_entries([{pos_integer(), Record.t()}]) :: [{pos_integer(), Record.t()}]
  defp unresolved_failed_entries(entries) do
    unresolved_ids =
      entries
      |> Enum.map(fn {_seq, record} -> record end)
      |> unresolved_failed_records()
      |> Map.values()
      |> MapSet.new(& &1.id)

    Enum.filter(entries, fn {_seq, record} -> MapSet.member?(unresolved_ids, record.id) end)
  end

  @doc "Returns true when any retained record was interrupted before an observed end."
  @spec interrupted?(t()) :: boolean()
  def interrupted?(%__MODULE__{records: records}) do
    Enum.any?(records, fn {_id, {_seq, record}} ->
      match?(%Record{status: {:interrupted, _reason}}, record)
    end)
  end

  @spec update(t(), Record.id(), Record.epoch(), (Record.t() -> Record.t())) :: t()
  defp update(ledger, id, epoch, fun) do
    case fetch_report_entry(ledger, id, epoch) do
      {:ok, {seq, record}} -> put(ledger, seq, fun.(record))
      :error -> ledger
    end
  end

  @spec fetch_report_entry(t(), Record.id(), Record.epoch()) ::
          {:ok, {pos_integer(), Record.t()}} | :error
  defp fetch_report_entry(%__MODULE__{records: records}, id, epoch) do
    case records do
      %{^id => {_, %Record{epoch: ^epoch}} = entry} -> {:ok, entry}
      _unknown_or_stale -> :error
    end
  end

  @doc "Marks every running job interrupted, for example when its JobOwner died."
  @spec interrupt_running(t(), Record.interrupt_reason(), DateTime.t()) :: t()
  def interrupt_running(%__MODULE__{} = ledger, reason, now) do
    records =
      Map.new(ledger.records, fn {id, {seq, record}} ->
        {id, {seq, Record.interrupt(record, reason, now)}}
      end)

    %{ledger | records: records}
  end

  @doc """
  Restores a ledger read from a saved snapshot.

  No JobOwner survives a restart, so every record still running when the snapshot was written becomes `{:interrupted, :restart}`. The job is never reported as running and never rerun. A background job gets a pending notice. `next_seq` is kept, so an old handle never resolves to a new job.
  """
  @spec restore(t(), DateTime.t()) :: t()
  def restore(%__MODULE__{} = ledger, %DateTime{} = now),
    do: interrupt_running(ledger, :restart, now)

  @doc "Returns the retained output reference of every record, for snapshot pinning."
  @spec references(t()) :: [Reference.t()]
  def references(%__MODULE__{} = ledger) do
    for {_id, {_seq, %Record{output_ref: %Reference{} = reference}}} <- ledger.records,
        do: reference
  end

  @doc "Encodes the ledger as a JSON-safe map. Records keep their admission order."
  @spec encode(t()) :: map()
  def encode(%__MODULE__{} = ledger) do
    records =
      ledger.records
      |> Map.values()
      |> Enum.sort_by(fn {seq, _record} -> seq end)
      |> Enum.map(fn {seq, record} -> %{"seq" => seq, "record" => Record.encode(record)} end)

    %{"version" => @encoding_version, "next_seq" => ledger.next_seq, "records" => records}
  end

  @doc """
  Decodes a ledger written by `encode/1`.

  A record must have the id allocated for its sequence number, and that sequence must be unique and below `next_seq`. Invalid records and ledgers above the retention limit are rejected. Call `restore/2` before installing a decoded ledger in a live Session.
  """
  @spec decode(term()) :: {:ok, t()} | {:error, :invalid_job_ledger}
  def decode(
        %{"version" => @encoding_version, "next_seq" => next_seq, "records" => records} = encoded
      )
      when map_size(encoded) == 3 and is_integer(next_seq) and next_seq > 0 and is_list(records) do
    with :ok <- check_retained_count(records),
         {:ok, records} <- decode_entries(records, next_seq, %{}, 0, %{}) do
      {:ok, %__MODULE__{records: records, next_seq: next_seq}}
    end
  end

  def decode(_invalid), do: {:error, :invalid_job_ledger}

  @spec check_retained_count([term()]) :: :ok | {:error, :invalid_job_ledger}
  defp check_retained_count(records) do
    if length(records) <= @max_retained, do: :ok, else: {:error, :invalid_job_ledger}
  end

  @typep records :: %{Record.id() => {pos_integer(), Record.t()}}
  @spec decode_entries([term()], pos_integer(), records(), non_neg_integer(), %{
          String.t() => true
        }) ::
          {:ok, records()} | {:error, :invalid_job_ledger}
  defp decode_entries([], _next_seq, acc, _running_count, _running_names), do: {:ok, acc}

  defp decode_entries(
         [%{"seq" => seq, "record" => %{"id" => id} = encoded} = entry | rest],
         next_seq,
         acc,
         running_count,
         running_names
       )
       when map_size(entry) == 2 and is_integer(seq) and seq > 0 and seq < next_seq and
              not is_map_key(acc, id) do
    if id == job_id(seq) do
      case Record.decode(encoded) do
        {:ok, record} ->
          decode_valid_entry(rest, next_seq, acc, id, seq, record, running_count, running_names)

        {:error, :invalid_job_record} ->
          {:error, :invalid_job_ledger}
      end
    else
      {:error, :invalid_job_ledger}
    end
  end

  defp decode_entries(_invalid, _next_seq, _acc, _running_count, _running_names),
    do: {:error, :invalid_job_ledger}

  @spec decode_valid_entry(
          [term()],
          pos_integer(),
          records(),
          Record.id(),
          pos_integer(),
          Record.t(),
          non_neg_integer(),
          %{String.t() => true}
        ) :: {:ok, records()} | {:error, :invalid_job_ledger}
  defp decode_valid_entry(
         rest,
         next_seq,
         acc,
         id,
         seq,
         %Record{status: :running, name: name} = record,
         running_count,
         running_names
       )
       when running_count < @max_running do
    if is_binary(name) and is_map_key(running_names, name) do
      {:error, :invalid_job_ledger}
    else
      next_names = if is_binary(name), do: Map.put(running_names, name, true), else: running_names

      decode_entries(
        rest,
        next_seq,
        Map.put(acc, id, {seq, record}),
        running_count + 1,
        next_names
      )
    end
  end

  defp decode_valid_entry(
         _rest,
         _next_seq,
         _acc,
         _id,
         _seq,
         %Record{status: :running},
         _running_count,
         _running_names
       ),
       do: {:error, :invalid_job_ledger}

  defp decode_valid_entry(rest, next_seq, acc, id, seq, record, running_count, running_names) do
    decode_entries(rest, next_seq, Map.put(acc, id, {seq, record}), running_count, running_names)
  end

  @spec job_id(pos_integer()) :: Record.id()
  defp job_id(seq), do: "job-" <> Integer.to_string(seq)

  @doc "Returns ended records whose notice is pending, oldest first."
  @spec pending_notices(t()) :: [Record.t()]
  def pending_notices(%__MODULE__{} = ledger) do
    ledger |> list() |> Enum.filter(&(&1.notice == :pending))
  end

  @doc "Marks the oldest FIFO prefix of pending job notices delivered. Out-of-order deliveries leave the ledger unchanged."
  @spec mark_notices_delivered(t(), [Record.id()]) :: t()
  def mark_notices_delivered(%__MODULE__{} = ledger, ids) when is_list(ids) do
    expected_pending = ledger |> pending_notices() |> Enum.map(& &1.id)
    expected_set = MapSet.new(expected_pending)
    delivered_pending = Enum.filter(ids, &MapSet.member?(expected_set, &1))

    if length(Enum.uniq(delivered_pending)) == length(delivered_pending) and
         Enum.take(expected_pending, length(delivered_pending)) == delivered_pending do
      Enum.reduce(delivered_pending, ledger, fn id, acc ->
        {:ok, {seq, record}} = Map.fetch(acc.records, id)
        put(acc, seq, Record.deliver_notice(record))
      end)
    else
      ledger
    end
  end

  @doc "Fetches one record by id."
  @spec fetch(t(), Record.id()) :: {:ok, Record.t()} | {:error, :job_not_found}
  def fetch(%__MODULE__{} = ledger, id) when is_binary(id) do
    case Map.fetch(ledger.records, id) do
      {:ok, {_seq, record}} -> {:ok, record}
      :error -> {:error, :job_not_found}
    end
  end

  def fetch(%__MODULE__{}, _id), do: {:error, :job_not_found}

  @doc "Returns every retained record, oldest admission first."
  @spec list(t()) :: [Record.t()]
  def list(%__MODULE__{} = ledger) do
    ledger.records
    |> Map.values()
    |> Enum.sort_by(fn {seq, _record} -> seq end)
    |> Enum.map(fn {_seq, record} -> record end)
  end

  @doc "Returns the number of running jobs."
  @spec running_count(t()) :: non_neg_integer()
  def running_count(%__MODULE__{} = ledger) do
    Enum.count(ledger.records, fn {_id, {_seq, record}} -> Record.running?(record) end)
  end

  @spec check_unique_running_service(t(), Record.spec()) ::
          :ok | {:error, {:service_already_running, String.t()}}
  defp check_unique_running_service(ledger, spec) do
    case Map.get(spec, :name) do
      name when is_binary(name) ->
        if running_service(ledger, name) == nil,
          do: :ok,
          else: {:error, {:service_already_running, name}}

      _unnamed ->
        :ok
    end
  end

  @spec check_running_limit(t()) :: :ok | {:error, limit_error()}
  defp check_running_limit(ledger) do
    if running_count(ledger) >= @max_running,
      do: {:error, {:job_limit, :session, @max_running}},
      else: :ok
  end

  @spec make_room(t()) :: {:ok, t()} | {:error, limit_error()}
  defp make_room(%__MODULE__{records: records} = ledger) when map_size(records) < @max_retained,
    do: {:ok, ledger}

  defp make_room(%__MODULE__{} = ledger) do
    evictable =
      Enum.filter(ledger.records, fn {_id, {_seq, record}} -> Record.evictable?(record) end)

    case evictable do
      [] ->
        {:error, {:job_limit, :retained, @max_retained}}

      candidates ->
        {oldest_id, _entry} = Enum.min_by(candidates, fn {_id, {seq, _record}} -> seq end)
        {:ok, %{ledger | records: Map.delete(ledger.records, oldest_id)}}
    end
  end

  @spec put(t(), pos_integer(), Record.t()) :: t()
  defp put(ledger, seq, %Record{id: id} = record),
    do: %{ledger | records: Map.put(ledger.records, id, {seq, record})}
end
