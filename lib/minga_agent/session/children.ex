defmodule MingaAgent.Session.Children do
  @moduledoc """
  The parent Session's child agents: the ledger that records them, the runners that drive them, and the tool calls waiting on them.

  The Session owns this struct and calls these functions from its own process. They change the ledger and carry out the effects that go with each change: starting a runner when a slot frees, telling a runner to stop or follow up, and answering a waiting tool call once the children it waits on have ended. Delivering a result to the agent is the Session's job, through its pending notices.
  """

  alias MingaAgent.Session.ChildLedger
  alias MingaAgent.Session.ChildLedger.Record
  alias MingaAgent.Subagent.AgentType
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.Subagent.Launch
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

  @typep launch_state ::
           %{
             receipt: Launch.t(),
             handle: Handle.t(),
             from: GenServer.from(),
             monitor: reference() | nil,
             timer: reference(),
             tag: reference(),
             authority: reference() | nil,
             phase: :awaiting_ready | :finalizing,
             deferred_ready: {:ok, reference()} | nil,
             runner_exit: {term(), DateTime.t()} | nil
           }
           | {:accepted, Launch.t(), reference()}

  @type t :: %__MODULE__{
          ledger: ChildLedger.t(),
          refs: %{reference() => pid()},
          capabilities: %{pid() => {reference(), reference()}},
          starts: %{reference() => launch_state()},
          waiters: [waiter()],
          supervisor: GenServer.server(),
          manager: GenServer.server()
        }

  @enforce_keys [:supervisor, :manager]
  defstruct ledger: ChildLedger.new(),
            refs: %{},
            capabilities: %{},
            starts: %{},
            waiters: [],
            supervisor: nil,
            manager: nil

  @doc "Returns an empty set of children that start their runners under `supervisor` and their sessions through `manager`."
  @spec new(GenServer.server(), GenServer.server()) :: t()
  def new(supervisor, manager), do: %__MODULE__{supervisor: supervisor, manager: manager}

  @doc "Admits one child per task and starts as many as the running limit allows. The rest wait for a slot."
  @spec spawn(t(), String.t(), [%{agent: AgentType.t(), task: String.t()}, ...], DateTime.t()) ::
          {:ok, [Record.t()], t()} | {:error, ChildLedger.limit_error()}
  def spawn(%__MODULE__{} = children, context, [_ | _] = tasks, %DateTime{} = now) do
    specs = Enum.map(tasks, &Map.put(&1, :context, context))

    with {:ok, records, ledger} <- ChildLedger.admit(children.ledger, specs, now) do
      shut_down_evicted(children, ledger)
      children = start_ready(%{children | ledger: ledger}, now)
      {:ok, Enum.map(records, &fetch!(children, &1.id)), children}
    end
  end

  @doc "Checks the private capability assigned to the runner's current request."
  @spec authorized_run?(t(), pid(), term()) :: boolean()
  def authorized_run?(children, runner, key) when is_reference(key),
    do: match?({_owner, ^key}, Map.get(children.capabilities, runner))

  def authorized_run?(_children, _runner, _key), do: false

  @doc "Remembers the exact startup awaiting its hosting manager's acknowledgment."
  @spec begin_start(t(), Launch.t(), Handle.t(), GenServer.from(), reference()) :: t()
  def begin_start(children, %Launch{ref: ref, manager: manager} = receipt, handle, from, tag) do
    start = %{
      receipt: receipt,
      handle: handle,
      from: from,
      monitor: Process.monitor(manager),
      timer: Process.send_after(self(), {:runner_child_start_timeout, receipt, tag}, 30_000),
      tag: tag,
      authority: nil,
      phase: :awaiting_ready,
      deferred_ready: nil,
      runner_exit: nil
    }

    %{children | starts: Map.put(children.starts, ref, start)}
  end

  @doc "Records the private broker authority from an exact readiness acknowledgment."
  @spec finalize_start(t(), Launch.t(), reference(), reference()) ::
          {:ok, Handle.t(), t()} | :stale
  def finalize_start(children, %Launch{ref: ref} = receipt, tag, authority)
      when is_reference(authority) do
    case Map.get(children.starts, ref) do
      %{receipt: ^receipt, tag: ^tag, phase: :awaiting_ready, handle: handle} = pending ->
        Process.cancel_timer(pending.timer)
        timer = Process.send_after(self(), {:runner_child_reconcile, receipt, tag}, 1_000)

        pending = %{
          pending
          | authority: authority,
            phase: :finalizing,
            deferred_ready: nil,
            timer: timer
        }

        {:ok, handle, put_start(children, ref, pending)}

      _stale ->
        :stale
    end
  end

  @doc "Returns the waiting caller for an exact acknowledgment, retaining ownership on success."
  @spec finish_start(t(), Launch.t(), reference(), reference() | nil, :ok | {:error, term()}) ::
          {:ok, GenServer.from(), Handle.t(), {term(), DateTime.t()} | nil, t()} | :stale
  def finish_start(children, %Launch{ref: ref} = receipt, tag, authority, result) do
    case Map.pop(children.starts, ref) do
      {%{receipt: ^receipt, tag: ^tag, authority: ^authority} = start, remaining}
      when is_reference(authority) or result != :ok ->
        close_start_watch(start)
        starts = finish_start_ownership(remaining, start, result)
        {:ok, start.from, start.handle, start.runner_exit, %{children | starts: starts}}

      _stale ->
        :stale
    end
  end

  @spec finish_start_ownership(map(), map(), :ok | {:error, term()}) :: map()
  defp finish_start_ownership(starts, %{receipt: receipt, authority: authority}, :ok),
    do: Map.put(starts, receipt.ref, {:accepted, receipt, authority})

  defp finish_start_ownership(starts, start, {:error, _reason}) do
    retire_start_authority(start)
    starts
  end

  @doc "Finds the pending launch whose hosting manager went down before acknowledging it."
  @spec pending_start_for_manager(t(), reference(), pid()) ::
          {Launch.t(), reference(), reference() | nil} | nil
  def pending_start_for_manager(children, monitor, manager) do
    Enum.find_value(children.starts, fn
      {_ref,
       %{
         receipt: %Launch{manager: ^manager} = receipt,
         monitor: ^monitor,
         tag: tag,
         authority: authority
       }} ->
        {receipt, tag, authority}

      _other ->
        nil
    end)
  end

  @doc "Reports whether the host can still commit publication under an issued finalization."
  @spec finalizing?(t()) :: boolean()
  def finalizing?(children),
    do: Enum.any?(children.starts, fn {_ref, start} -> match?(%{phase: :finalizing}, start) end)

  @doc "Holds exact readiness until a parked replacement succeeds or fails."
  @spec defer_readiness(t(), Launch.t(), reference(), reference()) :: t()
  def defer_readiness(children, %Launch{ref: ref} = receipt, tag, authority) do
    case Map.get(children.starts, ref) do
      %{receipt: ^receipt, tag: ^tag, phase: :awaiting_ready} = start ->
        put_start(children, ref, %{start | deferred_ready: {:ok, authority}})

      _stale ->
        children
    end
  end

  @doc "Returns readiness replies held during a parked replacement."
  @spec deferred_readiness(t()) :: [{Launch.t(), reference(), {:ok, reference()}}]
  def deferred_readiness(children) do
    for {_ref, %{receipt: receipt, tag: tag, deferred_ready: {:ok, _} = result}} <-
          children.starts,
        do: {receipt, tag, result}
  end

  @doc "Returns the outstanding publication identity, which survives a runner exit or disconnect."
  @spec finalization_authority(t(), Launch.t(), reference()) :: reference() | nil
  def finalization_authority(children, %Launch{ref: ref} = receipt, tag) do
    case Map.get(children.starts, ref) do
      %{receipt: ^receipt, tag: ^tag, phase: :finalizing, authority: authority} -> authority
      _stale -> nil
    end
  end

  @doc "Schedules reconciliation with the same host, not a replacement registered manager."
  @spec reconcile_start(t(), Launch.t(), reference(), boolean()) :: t()
  def reconcile_start(children, %Launch{ref: ref, manager: manager} = receipt, tag, disconnected?) do
    case Map.get(children.starts, ref) do
      %{receipt: ^receipt, tag: ^tag, phase: :finalizing} = start ->
        monitor = if disconnected?, do: nil, else: start.monitor

        monitor =
          if node(manager) == node() or node(manager) in Node.list(:connected) do
            monitor = monitor || Process.monitor(manager)
            MingaAgent.SessionManager.reconcile_runner_child(receipt, start.authority, tag)
            monitor
          else
            monitor
          end

        Process.cancel_timer(start.timer)
        timer = Process.send_after(self(), {:runner_child_reconcile, receipt, tag}, 1_000)
        put_start(children, ref, %{start | monitor: monitor, timer: timer})

      _stale ->
        children
    end
  end

  @spec put_start(t(), reference(), map()) :: t()
  defp put_start(children, ref, start),
    do: %{children | starts: Map.put(children.starts, ref, start)}

  @doc "Records the session of the runner whose startup the parent has accepted."
  @spec attach(t(), Record.id(), pid(), Handle.t()) :: t()
  def attach(%__MODULE__{} = children, id, runner, %Handle{} = handle) do
    meta = %{remote_host: handle.host, worktree_path: handle.worktree_path, branch: handle.branch}

    ledger =
      ChildLedger.attach(children.ledger, id, runner, handle.session_id, handle.model, meta)

    %{children | ledger: ledger}
  end

  @doc "Applies a runner report and returns the record only when the report settled a request."
  @spec event(t(), Record.id(), pid(), term(), DateTime.t()) ::
          {:ok, t()} | {:settled, Record.t(), t()} | :stale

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
    children = %{children | refs: refs}

    case Enum.find(children.starts, fn {_ref, start} ->
           match?(%{phase: :finalizing, receipt: %Launch{runner: ^runner}}, start)
         end) do
      {launch_ref, start} ->
        put_start(children, launch_ref, %{start | runner_exit: {reason, now}})

      nil ->
        finish_runner_exit(children, runner, {reason, now})
    end
  end

  @doc "Applies a runner exit held until its already-issued publication decision settled."
  @spec finish_runner_exit(t(), pid(), {term(), DateTime.t()} | nil) :: t()
  def finish_runner_exit(children, _runner, nil), do: children

  def finish_runner_exit(children, runner, {reason, now}) do
    %{
      children
      | capabilities: Map.delete(children.capabilities, runner),
        starts: retire_runner_starts(children.starts, runner),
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
        {_owner, run} = Map.fetch!(children.capabilities, runner)
        Runner.steer(runner, run, text)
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
        {_owner, run} = Map.fetch!(children.capabilities, runner)
        Runner.stop(runner, run)
        {:ok, children}

      {:ok, %Record{status: :running}} ->
        {:ok, children}

      {:ok, %Record{}} ->
        {:error, :already_ended}

      {:error, :child_not_found} = error ->
        error
    end
  end

  @doc "Resolves the current runner only if it owns this exact hosted child Session."
  @spec runner_for_child(t(), Record.id(), pid()) ::
          {:ok, pid(), reference()} | {:error, :stale_child}
  def runner_for_child(%__MODULE__{} = children, id, child) do
    with {:ok, %Record{runner: runner}} when is_pid(runner) <-
           ChildLedger.fetch(children.ledger, id),
         {:ok, {_owner, run}} <- Map.fetch(children.capabilities, runner) do
      if Enum.any?(children.starts, &accepted_child?(&1, runner, child)),
        do: {:ok, runner, run},
        else: {:error, :stale_child}
    else
      _stale -> {:error, :stale_child}
    end
  end

  @spec accepted_child?({reference(), launch_state()}, pid(), pid()) :: boolean()
  defp accepted_child?(
         {_key, {:accepted, %Launch{runner: runner, child: child}, _}},
         runner,
         child
       ),
       do: true

  defp accepted_child?(_start, _runner, _child), do: false

  @doc "Routes an exact user stop rather than stopping whatever request the child has now."
  @spec stop_turn(t(), Record.id(), pid(), {String.t(), String.t()}) ::
          :ok | {:error, :stale_child}
  def stop_turn(%__MODULE__{} = children, id, child, turn) do
    with {:ok, runner, run} <- runner_for_child(children, id, child) do
      Runner.stop_turn(runner, run, turn)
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
    Enum.each(children.starts, fn {_ref, start} -> retire_start(start) end)
    %{children | waiters: [], starts: %{}, refs: %{}, capabilities: %{}}
  end

  @doc "Retires the replaced conversation's children and waiters, keeping the runner infrastructure."
  @spec replace_conversation(t()) :: t()
  def replace_conversation(%__MODULE__{} = children) do
    retired = teardown(children)
    Enum.each(ChildLedger.runners(children.ledger), &shut_down_runner(children, &1))

    Enum.each(children.waiters, fn waiter ->
      GenServer.reply(waiter.from, {:error, :conversation_replaced})
    end)

    Enum.each(children.starts, fn {_ref, start} -> reply_retired_start(start) end)
    %{retired | ledger: ChildLedger.new()}
  end

  @doc "Returns every retained child, oldest first."
  @spec list(t()) :: [Record.t()]
  def list(%__MODULE__{ledger: ledger}), do: ChildLedger.list(ledger)

  # ── Internals ──────────────────────────────────────────────────────────────

  @spec start_receipt(launch_state()) :: Launch.t()
  defp start_receipt(%{receipt: receipt}), do: receipt
  defp start_receipt({:accepted, receipt, _authority}), do: receipt

  @spec close_start_watch(map()) :: :ok
  defp close_start_watch(start) do
    if start.monitor, do: Process.demonitor(start.monitor, [:flush])
    Process.cancel_timer(start.timer)
    :ok
  end

  @spec retire_start(launch_state()) :: :ok
  defp retire_start(%{} = start) do
    close_start_watch(start)
    retire_start_authority(start)
  end

  defp retire_start({:accepted, receipt, authority}),
    do: MingaAgent.SessionManager.retire_runner_child(receipt, authority)

  @spec retire_start_authority(map()) :: :ok
  defp retire_start_authority(%{receipt: receipt, authority: authority})
       when is_reference(authority),
       do: MingaAgent.SessionManager.retire_runner_child(receipt, authority)

  defp retire_start_authority(%{
         authority: nil,
         receipt: receipt,
         deferred_ready: {:ok, authority}
       }),
       do: MingaAgent.SessionManager.retire_runner_child(receipt, authority)

  defp retire_start_authority(%{authority: nil}), do: :ok

  @spec reply_retired_start(launch_state()) :: :ok
  defp reply_retired_start(%{from: from}), do: GenServer.reply(from, {:error, :retired_child})
  defp reply_retired_start({:accepted, _, _}), do: :ok

  @spec retire_runner_starts(%{reference() => launch_state()}, pid()) :: %{
          reference() => launch_state()
        }
  defp retire_runner_starts(starts, runner) do
    Map.reject(starts, fn {_ref, start} ->
      case start_receipt(start) do
        %Launch{runner: ^runner} ->
          retire_start(start)
          reply_retired_start(start)
          true

        _other ->
          false
      end
    end)
  end

  @spec start_ready(t(), DateTime.t()) :: t()
  defp start_ready(children, now) do
    children = bind_ready_runners(children, now)
    {started, ledger} = ChildLedger.start_ready(children.ledger)
    children = %{children | ledger: ledger}

    Enum.reduce(started, children, fn
      {%Record{runner: runner} = record, prompt}, children
      when is_pid(runner) and is_binary(prompt) ->
        {owner, _previous_run} = Map.fetch!(children.capabilities, runner)
        run = make_ref()
        Runner.follow_up(runner, owner, run, prompt, record.run_seq)
        %{children | capabilities: Map.put(children.capabilities, runner, {owner, run})}

      _initial_start, children ->
        children
    end)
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
    owner = make_ref()
    run = make_ref()

    opts = [
      parent: self(),
      owner_key: owner,
      run_key: run,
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
            capabilities: Map.put(children.capabilities, runner, {owner, run}),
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
    shut_down_runner(children, runner)
    children = %{children | capabilities: Map.delete(children.capabilities, runner)}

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
  @spec shut_down_evicted(t(), ChildLedger.t()) :: :ok
  defp shut_down_evicted(children, kept) do
    kept_runners = MapSet.new(ChildLedger.runners(kept))

    children.ledger
    |> ChildLedger.runners()
    |> Enum.reject(&MapSet.member?(kept_runners, &1))
    |> Enum.each(&shut_down_runner(children, &1))
  end

  @spec shut_down_runner(t(), pid()) :: :ok
  defp shut_down_runner(children, runner) do
    {owner, _run} = Map.fetch!(children.capabilities, runner)
    Runner.shut_down(runner, owner)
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
