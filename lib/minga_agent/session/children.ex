defmodule MingaAgent.Session.Children do
  @moduledoc """
  The parent Session's child agents: the ledger that records them, the runners that drive them, and the tool calls waiting on them.

  The Session owns this struct and calls these functions from its own process. They change the ledger and carry out the effects that go with each change: starting a runner when a slot frees, telling a runner to stop or follow up, and answering a waiting tool call once the children it waits on have ended. Delivering a result to the agent is the Session's job, through its pending notices.
  """

  alias MingaAgent.Session.ChildLedger
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Subagent.AgentType
  alias MingaAgent.Subagent.Runner

  @typedoc "A tool call waiting for children to end."
  @type waiter :: %{
          from: GenServer.from(),
          ids: [Record.id()],
          key: reference(),
          timer: reference()
        }

  @typedoc "What a wait returns: each child's record, and whether the wait ran out of time first."
  @type wait_result :: %{records: [Record.t()], timed_out?: boolean()}

  @typedoc "Why a child wait could not complete."
  @type wait_error :: {:child_not_found, Record.id()} | :conversation_replaced

  @type t :: %__MODULE__{
          ledger: ChildLedger.t(),
          refs: %{reference() => pid()},
          waiters: [waiter()],
          supervisor: GenServer.server(),
          manager: GenServer.server()
        }

  @enforce_keys [:supervisor, :manager]
  defstruct ledger: ChildLedger.new(), refs: %{}, waiters: [], supervisor: nil, manager: nil

  @doc "Returns an empty set of children that start their runners under `supervisor` and their sessions through `manager`."
  @spec new(GenServer.server(), GenServer.server()) :: t()
  def new(supervisor, manager), do: %__MODULE__{supervisor: supervisor, manager: manager}

  @doc "Admits one child per task and starts as many as the running limit allows. The rest wait for a slot."
  @spec spawn(t(), String.t(), [%{agent: AgentType.t(), task: String.t()}, ...], DateTime.t()) ::
          {:ok, [Record.t()], t()} | {:error, ChildLedger.limit_error()}
  def spawn(%__MODULE__{} = children, context, [_ | _] = tasks, %DateTime{} = now) do
    specs = Enum.map(tasks, &Map.put(&1, :context, context))

    with {:ok, records, ledger} <- ChildLedger.admit(children.ledger, specs, now) do
      shut_down_evicted(children.ledger, ledger)
      children = start_ready(%{children | ledger: ledger}, now)
      {:ok, Enum.map(records, &fetch!(children, &1.id)), children}
    end
  end

  @doc """
  Applies a runner's report about its child, and returns the record only when the report settled a request.

  The ledger ignores a report from any runner or run other than the one it records, so a runner from a replaced conversation cannot touch a reused child ID.
  """
  @spec event(t(), Record.id(), pid(), term(), DateTime.t()) ::
          {:ok, t()} | {:settled, Record.t(), t()} | :stale
  def event(%__MODULE__{} = children, id, runner, {:started, session_id, model}, _now)
      when is_binary(session_id) do
    {:ok,
     %{children | ledger: ChildLedger.attach(children.ledger, id, runner, session_id, model)}}
  end

  def event(%__MODULE__{} = children, id, runner, {:started, session_id, model, meta}, _now)
      when is_binary(session_id) and is_map(meta) do
    ledger = ChildLedger.attach(children.ledger, id, runner, session_id, model, meta)
    {:ok, %{children | ledger: ledger}}
  end

  def event(%__MODULE__{} = children, id, runner, {:settled, outcome, text, rep_seq}, now) do
    case ChildLedger.settle(children.ledger, id, runner, rep_seq, outcome, text, now) do
      {:ok, record, ledger} ->
        children =
          %{children | ledger: ledger}
          |> start_ready(now)
          |> answer_waiters()

        {:settled, record, children}

      :stale ->
        :stale
    end
  end

  # A message for a working child reached its runner after that request settled.
  # The settle report came first, so the child has ended and the message starts a follow-up the ledger counts.
  # A child that is still running refused the message, so it is dropped rather than sent back to the runner in a loop.
  def event(%__MODULE__{} = children, id, runner, {:steer_missed, text}, now) do
    with {:ok, %Record{status: {:ended, _outcome}, runner: ^runner}} <- fetch(children, id),
         {:ok, ledger} <- ChildLedger.follow_up(children.ledger, id, text) do
      {:ok, start_ready(%{children | ledger: ledger}, now)}
    else
      _running_or_stale -> :stale
    end
  end

  def event(%__MODULE__{}, _id, _runner, _event, _now), do: :stale

  @doc "Records that a runner exited: a child it was still driving ends failed, and its slot frees."
  @spec runner_down(t(), reference(), term(), DateTime.t()) :: t()
  def runner_down(%__MODULE__{} = children, ref, reason, now) do
    {runner, refs} = Map.pop(children.refs, ref)

    %{
      children
      | refs: refs,
        ledger: ChildLedger.runner_down(children.ledger, runner, reason, now)
    }
    |> start_ready(now)
    |> answer_waiters()
  end

  @doc """
  Waits for the named children, or every unfinished child when `ids` is empty, to end.

  Answers at once when they already have; otherwise the caller is answered when they end or `timeout_ms` passes. Pending notices remain queued until explicit notice delivery.
  """
  @spec await(t(), GenServer.from(), [Record.id()], non_neg_integer()) ::
          {:reply, {:ok, wait_result()} | {:error, {:child_not_found, Record.id()}}, t()}
          | {:noreply, t()}
  def await(%__MODULE__{} = children, from, ids, timeout_ms) do
    case resolve_ids(children, ids) do
      {:ok, []} ->
        {:reply, {:ok, %{records: [], timed_out?: false}}, children}

      {:ok, ids} ->
        cond do
          not caller_alive?(from) ->
            {:reply, {:ok, %{records: [], timed_out?: false}}, children}

          Enum.all?(ids, &ended?(children, &1)) ->
            {children, result} = take(children, ids, false)
            {:reply, {:ok, result}, children}

          true ->
            key = make_ref()
            timer = Process.send_after(self(), {:child_wait_timeout, key}, timeout_ms)
            waiter = %{from: from, ids: ids, key: key, timer: timer}
            {:noreply, %{children | waiters: [waiter | children.waiters]}}
        end

      {:error, _reason} = error ->
        {:reply, error, children}
    end
  end

  @doc "Answers the waiter whose timer fired with the children's current state."
  @spec wait_timed_out(t(), reference()) :: t()
  def wait_timed_out(%__MODULE__{} = children, key) do
    case Enum.split_with(children.waiters, &(&1.key == key)) do
      {[waiter], rest} ->
        reply(%{children | waiters: rest}, waiter, true)

      {[], _waiters} ->
        children
    end
  end

  @doc """
  Sends a child a message. A working child gets it within its current request; an ended child starts a new request with it, when a running slot is free.
  """
  @spec message(t(), Record.id(), String.t(), DateTime.t()) ::
          {:ok, t()}
          | {:error, :child_not_found | :child_starting | :child_busy | :child_session_gone}
  def message(%__MODULE__{} = children, id, text, now) do
    case ChildLedger.fetch(children.ledger, id) do
      {:ok, %Record{status: :running, runner: runner, session_id: session_id}}
      when is_pid(runner) and is_binary(session_id) ->
        Runner.steer(runner, text)
        {:ok, children}

      {:ok, %Record{status: status}} when status in [:running, :queued] ->
        {:error, :child_starting}

      {:ok, %Record{}} ->
        with {:ok, ledger} <- ChildLedger.follow_up(children.ledger, id, text) do
          {:ok, start_ready(%{children | ledger: ledger}, now)}
        end

      {:error, :child_not_found} = error ->
        error
    end
  end

  @doc "Stops a child: a queued one ends at once; a running one is asked to stop and reports when it has."
  @spec stop(t(), Record.id(), DateTime.t()) ::
          {:ok, t()} | {:error, :child_not_found | :already_ended}
  def stop(%__MODULE__{} = children, id, now) do
    case ChildLedger.fetch(children.ledger, id) do
      {:ok, %Record{status: :queued, runner: runner}} ->
        children = retire_queued_runner(children, runner)
        {:ok, ledger} = ChildLedger.cancel_queued(children.ledger, id, now)
        {:ok, answer_waiters(%{children | ledger: ledger})}

      {:ok, %Record{status: :running, runner: runner}} when is_pid(runner) ->
        Runner.stop(runner)
        {:ok, children}

      {:ok, %Record{status: :running}} ->
        {:ok, children}

      {:ok, %Record{}} ->
        {:error, :already_ended}

      {:error, :child_not_found} = error ->
        error
    end
  end

  @doc "Returns ended children whose result the agent has not received."
  @spec pending_notices(t()) :: [Record.t()]
  def pending_notices(%__MODULE__{ledger: ledger}), do: ChildLedger.pending_notices(ledger)

  @doc "Marks the given children's results delivered."
  @spec mark_delivered(t(), [Record.id()]) :: t()
  def mark_delivered(%__MODULE__{} = children, ids),
    do: %{children | ledger: ChildLedger.mark_notices_delivered(children.ledger, ids)}

  @doc "Fetches one child by id."
  @spec fetch(t(), Record.id()) :: {:ok, Record.t()} | {:error, :child_not_found}
  def fetch(%__MODULE__{ledger: ledger}, id), do: ChildLedger.fetch(ledger, id)

  @doc "Cancels open waiter timers and demonitors runner references during session teardown without dropping pending notices."
  @spec teardown(t()) :: t()
  def teardown(%__MODULE__{} = children) do
    Enum.each(children.waiters, &Process.cancel_timer(&1.timer))
    Enum.each(Map.keys(children.refs), &Process.demonitor(&1, [:flush]))
    %{children | waiters: [], refs: %{}}
  end

  @doc "Retires the replaced conversation's children and waiters, keeping the runner infrastructure."
  @spec replace_conversation(t()) :: t()
  def replace_conversation(%__MODULE__{} = children) do
    retired = teardown(children)

    # The same stop a crashed parent gives its runners, so it has the same limits.
    # A child mid-start can leave its session up briefly, a stop that times out can leave it running,
    # and a running Git command finishes. The fresh ledger ignores anything such a child reports.
    Enum.each(ChildLedger.runners(children.ledger), &Runner.shut_down/1)

    Enum.each(children.waiters, fn waiter ->
      GenServer.reply(waiter.from, {:error, :conversation_replaced})
    end)

    %{retired | ledger: ChildLedger.new()}
  end

  @typedoc "The retained members and outcomes needed by the parent's transcript, without runner or routing state."
  @type activity :: %{
          Record.id() => %{
            call: MingaAgent.Tool.Invocation.key() | nil,
            task: String.t(),
            status: Record.status(),
            result: String.t() | nil
          }
        }

  @doc "Projects the authoritative child requests for the parent conversation's activity rows."
  @spec activity(t()) :: activity()
  def activity(%__MODULE__{} = children) do
    Map.new(list(children), fn record ->
      {record.id,
       %{call: record.call, task: record.task, status: record.status, result: record.output}}
    end)
  end

  @doc "Returns every retained child, oldest first."
  @spec list(t()) :: [Record.t()]
  def list(%__MODULE__{ledger: ledger}), do: ChildLedger.list(ledger)

  # ── Internals ──────────────────────────────────────────────────────────────

  @spec start_ready(t(), DateTime.t()) :: t()
  defp start_ready(children, now) do
    children = bind_ready_runners(children, now)
    {started, ledger} = ChildLedger.start_ready(children.ledger)
    children = %{children | ledger: ledger}

    Enum.each(started, fn
      {%Record{runner: runner} = record, prompt} when is_pid(runner) and is_binary(prompt) ->
        Runner.follow_up(runner, prompt, record.run_seq)

      _initial_start ->
        :ok
    end)

    children
  end

  @spec bind_ready_runners(t(), DateTime.t()) :: t()
  defp bind_ready_runners(children, now) do
    free = max(ChildLedger.max_running() - ChildLedger.running_count(children.ledger), 0)

    queued =
      children.ledger
      |> ChildLedger.list()
      |> Enum.filter(&(&1.status == :queued))

    bind_queued_slots(children, queued, free, now)
  end

  @spec bind_queued_slots(t(), [Record.t()], non_neg_integer(), DateTime.t()) :: t()
  defp bind_queued_slots(children, _queued, 0, _now), do: children
  defp bind_queued_slots(children, [], _remaining, _now), do: children

  defp bind_queued_slots(children, [%Record{runner: runner} | rest], remaining, now)
       when is_pid(runner),
       do: bind_queued_slots(children, rest, remaining - 1, now)

  defp bind_queued_slots(children, [%Record{} = record | rest], remaining, now) do
    opts = [
      parent: self(),
      id: record.id,
      agent: record.agent,
      task: record.task,
      call: record.call,
      host: record.host,
      platform: record.platform,
      worktree: record.worktree,
      prompt: AgentType.prompt(record.agent, record.context, record.task),
      session_manager: children.manager,
      run_seq: record.run_seq
    ]

    case DynamicSupervisor.start_child(children.supervisor, {Runner, opts}) do
      {:ok, runner} ->
        ref = Process.monitor(runner)

        updated = %{
          children
          | refs: Map.put(children.refs, ref, runner),
            ledger: ChildLedger.bind_runner(children.ledger, record.id, runner)
        }

        bind_queued_slots(updated, rest, remaining - 1, now)

      {:error, reason} ->
        message = "Could not start the child agent: #{inspect(reason, limit: 5)}"

        updated = %{
          children
          | ledger: ChildLedger.fail_start(children.ledger, record.id, message, now)
        }

        bind_queued_slots(updated, rest, remaining, now)
    end
  end

  @spec retire_queued_runner(t(), pid() | nil) :: t()
  defp retire_queued_runner(children, runner) when is_pid(runner) do
    Runner.shut_down(runner)

    case Enum.find(children.refs, fn {_ref, pid} -> pid == runner end) do
      {ref, ^runner} ->
        Process.demonitor(ref, [:flush])
        %{children | refs: Map.delete(children.refs, ref)}

      nil ->
        children
    end
  end

  defp retire_queued_runner(children, _runner), do: children

  @spec answer_waiters(t()) :: t()
  defp answer_waiters(children) do
    {done, waiting} =
      Enum.split_with(children.waiters, fn waiter ->
        Enum.all?(waiter.ids, &ended?(children, &1))
      end)

    Enum.reduce(done, %{children | waiters: waiting}, fn waiter, acc ->
      Process.cancel_timer(waiter.timer)
      reply(acc, waiter, false)
    end)
  end

  # A caller that died, such as a tool worker killed by an abort, consumes nothing.
  # Its results still reach the agent as notices.
  @spec reply(t(), waiter(), boolean()) :: t()
  defp reply(children, %{from: {caller, _tag} = from} = waiter, timed_out?) do
    if Process.alive?(caller) do
      {children, result} = take(children, waiter.ids, timed_out?)
      GenServer.reply(from, {:ok, result})
      children
    else
      children
    end
  end

  @spec caller_alive?(GenServer.from()) :: boolean()
  defp caller_alive?({caller, _tag}) when is_pid(caller), do: Process.alive?(caller)
  defp caller_alive?(_from), do: false

  # Admission evicted these records; their runners end the sessions they still hold.
  @spec shut_down_evicted(ChildLedger.t(), ChildLedger.t()) :: :ok
  defp shut_down_evicted(before, kept) do
    kept_runners = MapSet.new(ChildLedger.runners(kept))

    before
    |> ChildLedger.runners()
    |> Enum.reject(&MapSet.member?(kept_runners, &1))
    |> Enum.each(&Runner.shut_down/1)
  end

  # Returns the children's records without clearing pending notices; only explicit notice delivery marks them delivered.
  @spec take(t(), [Record.id()], boolean()) :: {t(), wait_result()}
  defp take(children, ids, timed_out?) do
    records = Enum.flat_map(ids, &List.wrap(fetch_or_nil(children, &1)))
    {children, %{records: records, timed_out?: timed_out?}}
  end

  @spec resolve_ids(t(), [Record.id()]) ::
          {:ok, [Record.id()]} | {:error, {:child_not_found, Record.id()}}
  defp resolve_ids(children, []) do
    {:ok, for(%Record{} = record <- list(children), not Record.ended?(record), do: record.id)}
  end

  defp resolve_ids(children, ids) do
    case Enum.find(ids, &match?({:error, _}, fetch(children, &1))) do
      nil -> {:ok, Enum.uniq(ids)}
      missing -> {:error, {:child_not_found, missing}}
    end
  end

  @spec ended?(t(), Record.id()) :: boolean()
  defp ended?(children, id) do
    case fetch(children, id) do
      {:ok, record} -> Record.ended?(record)
      {:error, :child_not_found} -> true
    end
  end

  @spec fetch_or_nil(t(), Record.id()) :: Record.t() | nil
  defp fetch_or_nil(children, id) do
    case fetch(children, id) do
      {:ok, record} -> record
      {:error, :child_not_found} -> nil
    end
  end

  @spec fetch!(t(), Record.id()) :: Record.t()
  defp fetch!(children, id) do
    {:ok, record} = fetch(children, id)
    record
  end
end
