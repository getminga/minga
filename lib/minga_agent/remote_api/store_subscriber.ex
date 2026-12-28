defmodule MingaAgent.RemoteAPI.StoreSubscriber do
  @moduledoc """
  Generic per-subscriber credit-gated relay that keeps a remote client synchronized with an ETS-backed `{epoch, rev}` store (ADR-0013 Decision 7).

  Subscribing calls the adapter's `snapshot/2` callback and returns the initial `{epoch, rev, entries}` snapshot (or `nil` if the store has not published yet). Subsequent events pass through `extract_dirty_keys/2` and deliver compact `{epoch, rev, upserts, deleted_ids}` deltas to the subscriber PID while enforcing at most one unacknowledged message in flight at a time. Mutations arriving before the client calls `ack/3` coalesce their dirty keys into a single follow-up delta.

  On a fresh `epoch`, a revision gap, a dirty-key set exceeding `:max_dirty_ids`, or a stale acknowledgement while idle, the relay automatically resyncs the subscriber with a fresh `{epoch, rev, entries}` snapshot. It monitors the subscriber PID across Erlang distribution so disconnected or crashed clients clean up their `Minga.Events` subscription automatically without any `Phoenix.PubSub` dependency.
  """

  use GenServer

  @default_max_dirty_ids 64

  @typedoc "Opaque handle returned by `start/4` and accepted by `ack/3`, `resync/1`, and `stop/1`."
  @type subscription :: %{pid: pid(), ref: reference()}

  @typedoc "Monotonic store version carrying a positive epoch and non-negative revision."
  @type version :: {pos_integer(), non_neg_integer()}

  @typedoc "Bounded store snapshot delivered on initial subscribe and resync."
  @type snapshot :: {pos_integer(), non_neg_integer(), term()}

  @typedoc "Compact store delta delivered between snapshots."
  @type delta :: {pos_integer(), non_neg_integer(), [term()], [term()]}

  @typedoc "Reason a full snapshot resync was requested or scheduled."
  @type resync_reason ::
          :initial
          | :manual
          | :epoch_changed
          | :revision_gap
          | :dirty_threshold
          | :stale_ack
          | :unavailable

  @typedoc "Committed baseline maintained by the relay between deltas."
  @type baseline :: %{
          epoch: pos_integer(),
          rev: non_neg_integer(),
          data: term()
        }

  @typedoc "Result of classifying an incoming message with `extract_dirty_keys/2`."
  @type dirty_event ::
          :ignore
          | {:versioned, version()}
          | {:check_snapshot, version() | nil}
          | {:dirty, MapSet.t(term()), version() | nil}
          | {:resync, resync_reason(), version() | nil}

  @typedoc "Mode passed to `diff_or_delta/3`."
  @type diff_mode :: :all | :dirty_only | MapSet.t(term())

  @typedoc "Result of comparing the current store state against the relay baseline."
  @type diff_result ::
          {:delta, delta(), baseline()}
          | {:snapshot, snapshot(), baseline()}
          | {:dirty, MapSet.t(term()), version()}
          | {:resync, resync_reason(), version() | nil}
          | {:unchanged, version()}
          | :unavailable

  @callback message_tags() :: {snapshot_tag :: atom(), delta_tag :: atom()}
  @callback subscribe_events(adapter_state :: term()) :: :ok
  @callback unsubscribe_events(adapter_state :: term()) :: :ok
  @callback snapshot(adapter_state :: term(), reason :: resync_reason()) ::
              {snapshot(), baseline()} | nil
  @callback extract_dirty_keys(event :: term(), adapter_state :: term()) :: dirty_event()
  @callback diff_or_delta(
              baseline :: baseline(),
              dirty_keys :: diff_mode(),
              adapter_state :: term()
            ) :: diff_result()

  @typep in_flight :: {:snapshot | :delta, pos_integer(), non_neg_integer()}

  @typep state :: %{
           adapter: module(),
           adapter_state: term(),
           snapshot_tag: atom(),
           delta_tag: atom(),
           subscriber: pid(),
           monitor: reference(),
           ref: reference(),
           max_dirty_ids: pos_integer(),
           initial_delivered?: boolean(),
           baseline: baseline() | nil,
           in_flight: in_flight() | nil,
           dirty_ids: MapSet.t(term()),
           pending_resync: resync_reason() | nil,
           observed_epoch: pos_integer() | nil,
           observed_rev: non_neg_integer() | nil
         }

  @doc "Returns the default coalesced dirty-key threshold before falling back to a full snapshot."
  @spec default_max_dirty_ids() :: pos_integer()
  def default_max_dirty_ids, do: @default_max_dirty_ids

  @doc "Starts an unlinked store subscriber relay using `adapter` for `subscriber` and returns its initial snapshot."
  @spec start(module(), pid(), term(), keyword()) ::
          {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(adapter, subscriber, adapter_state, opts \\ [])
      when is_atom(adapter) and is_pid(subscriber) and is_list(opts) do
    max_dirty_ids = Keyword.get(opts, :max_dirty_ids, @default_max_dirty_ids)
    last_epoch = Keyword.get(opts, :last_epoch)
    last_rev = Keyword.get(opts, :last_rev)

    with :ok <- validate_max_dirty_ids(max_dirty_ids),
         :ok <- validate_cursor(last_epoch, last_rev) do
      sub_ref = make_ref()
      init_args = {adapter, adapter_state, subscriber, sub_ref, max_dirty_ids}

      with {:ok, pid} <- GenServer.start(__MODULE__, init_args) do
        fetch_initial_snapshot(pid, sub_ref)
      end
    end
  end

  @doc "Acknowledges delivery of `{epoch, rev}`, releasing credit and flushing any coalesced delta or resync snapshot."
  @spec ack(subscription() | pid(), pos_integer(), non_neg_integer()) ::
          :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack(%{pid: pid, ref: ref}, epoch, rev)
      when is_pid(pid) and is_reference(ref) and is_integer(epoch) and epoch > 0 and
             is_integer(rev) and rev >= 0 do
    call_relay(pid, {:ack, ref, epoch, rev})
  end

  def ack(pid, epoch, rev)
      when is_pid(pid) and is_integer(epoch) and epoch > 0 and is_integer(rev) and rev >= 0 do
    call_relay(pid, {:ack, :any, epoch, rev})
  end

  def ack(_subscription, _epoch, _rev), do: {:error, :invalid_ack}

  @doc "Forces a synchronous full snapshot resync on an existing subscription, clearing any stalled credit gate."
  @spec resync(subscription() | pid()) ::
          {:ok, snapshot() | nil} | {:error, :not_found | :invalid_subscription}
  def resync(%{pid: pid, ref: ref}) when is_pid(pid) and is_reference(ref) do
    call_relay(pid, {:resync, ref})
  end

  def resync(pid) when is_pid(pid) do
    call_relay(pid, {:resync, :any})
  end

  def resync(_subscription), do: {:error, :invalid_subscription}

  @doc "Stops a running store subscriber relay."
  @spec stop(subscription() | pid()) :: :ok
  def stop(%{pid: pid}) when is_pid(pid), do: stop(pid)

  def stop(pid) when is_pid(pid) do
    GenServer.cast(pid, :unsubscribe)
  end

  # ── GenServer ──────────────────────────────────────────────────────────────

  @impl GenServer
  @spec init({module(), term(), pid(), reference(), pos_integer()}) :: {:ok, state()}
  def init({adapter, adapter_state, subscriber, sub_ref, max_dirty_ids}) do
    monitor = Process.monitor(subscriber)
    {snapshot_tag, delta_tag} = adapter.message_tags()
    :ok = adapter.subscribe_events(adapter_state)

    {:ok,
     %{
       adapter: adapter,
       adapter_state: adapter_state,
       snapshot_tag: snapshot_tag,
       delta_tag: delta_tag,
       subscriber: subscriber,
       monitor: monitor,
       ref: sub_ref,
       max_dirty_ids: max_dirty_ids,
       initial_delivered?: false,
       baseline: nil,
       in_flight: nil,
       dirty_ids: MapSet.new(),
       pending_resync: nil,
       observed_epoch: nil,
       observed_rev: nil
     }}
  end

  @impl GenServer
  def handle_call(:initial_snapshot, _from, state) do
    {snapshot, next_state} = capture_baseline(state, :initial)
    {:reply, {:ok, snapshot}, %{next_state | initial_delivered?: true}}
  end

  def handle_call({:ack, ref, epoch, rev}, _from, state) do
    if matching_ref?(state.ref, ref) do
      {:reply, :ok, apply_ack(state, epoch, rev)}
    else
      {:reply, {:error, :invalid_subscription}, state}
    end
  end

  def handle_call({:resync, ref}, _from, state) do
    if matching_ref?(state.ref, ref) do
      {snapshot, next_state} = capture_baseline(state, :manual)
      {:reply, {:ok, snapshot}, next_state}
    else
      {:reply, {:error, :invalid_subscription}, state}
    end
  end

  @impl GenServer
  def handle_cast(:unsubscribe, state) do
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, pid, _reason}, %{monitor: ref, subscriber: pid} = state) do
    {:stop, :normal, state}
  end

  def handle_info(msg, %{initial_delivered?: true} = state) do
    next_state =
      case state.adapter.extract_dirty_keys(msg, state.adapter_state) do
        :ignore ->
          state

        event ->
          state
          |> apply_dirty_event(event)
          |> maybe_flush()
      end

    {:noreply, next_state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state) do
    state.adapter.unsubscribe_events(state.adapter_state)
    :ok
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec fetch_initial_snapshot(pid(), reference()) ::
          {:ok, subscription(), snapshot() | nil} | {:error, term()}
  defp fetch_initial_snapshot(pid, sub_ref) do
    {:ok, snapshot} = GenServer.call(pid, :initial_snapshot)
    {:ok, %{pid: pid, ref: sub_ref}, snapshot}
  catch
    :exit, _reason -> {:error, :subscriber_down}
  end

  @spec call_relay(pid(), term()) :: term()
  defp call_relay(pid, message) do
    GenServer.call(pid, message)
  catch
    :exit, _reason -> {:error, :not_found}
  end

  @spec validate_max_dirty_ids(term()) :: :ok | {:error, :invalid_max_dirty_ids}
  defp validate_max_dirty_ids(value) when is_integer(value) and value > 0, do: :ok
  defp validate_max_dirty_ids(_value), do: {:error, :invalid_max_dirty_ids}

  @spec validate_cursor(term(), term()) :: :ok | {:error, :invalid_cursor}
  defp validate_cursor(nil, nil), do: :ok

  defp validate_cursor(epoch, rev)
       when is_integer(epoch) and epoch > 0 and is_integer(rev) and rev >= 0,
       do: :ok

  defp validate_cursor(_epoch, _rev), do: {:error, :invalid_cursor}

  @spec matching_ref?(reference(), reference() | :any) :: boolean()
  defp matching_ref?(_expected, :any), do: true
  defp matching_ref?(expected, expected), do: true
  defp matching_ref?(_expected, _other), do: false

  @spec capture_baseline(state(), resync_reason()) :: {snapshot() | nil, state()}
  defp capture_baseline(state, reason) do
    case state.adapter.snapshot(state.adapter_state, reason) do
      nil ->
        next_state = %{
          state
          | baseline: nil,
            in_flight: nil,
            dirty_ids: MapSet.new(),
            pending_resync: nil,
            observed_epoch: nil,
            observed_rev: nil
        }

        {nil, next_state}

      {{epoch, rev, _entries} = snapshot, baseline} ->
        next_state = %{
          state
          | baseline: baseline,
            in_flight: nil,
            dirty_ids: MapSet.new(),
            pending_resync: nil,
            observed_epoch: epoch,
            observed_rev: rev
        }

        {snapshot, next_state}
    end
  end

  @spec apply_ack(state(), pos_integer(), non_neg_integer()) :: state()
  defp apply_ack(%{in_flight: {_kind, epoch, rev}} = state, epoch, rev) do
    state
    |> Map.put(:in_flight, nil)
    |> maybe_flush()
  end

  defp apply_ack(%{in_flight: {_kind, _in_epoch, _in_rev}} = state, _epoch, _rev) do
    %{state | pending_resync: :stale_ack, dirty_ids: MapSet.new()}
  end

  defp apply_ack(%{baseline: %{epoch: epoch, rev: rev}} = state, epoch, rev), do: state

  defp apply_ack(state, _epoch, _rev) do
    state
    |> Map.merge(%{pending_resync: :stale_ack, dirty_ids: MapSet.new()})
    |> maybe_flush()
  end

  @spec apply_dirty_event(state(), dirty_event()) :: state()
  defp apply_dirty_event(%{baseline: nil} = state, {:versioned, {epoch, rev}}) do
    mark_resync(state, :initial, {epoch, rev})
  end

  defp apply_dirty_event(%{observed_epoch: obs_epoch} = state, {:versioned, {epoch, rev}})
       when epoch != obs_epoch do
    mark_resync(state, :epoch_changed, {epoch, rev})
  end

  defp apply_dirty_event(%{observed_rev: obs_rev} = state, {:versioned, {_epoch, rev}})
       when rev <= obs_rev do
    state
  end

  defp apply_dirty_event(%{observed_rev: obs_rev} = state, {:versioned, {epoch, rev}})
       when rev > obs_rev + 1 do
    mark_resync(state, :revision_gap, {epoch, rev})
  end

  defp apply_dirty_event(%{pending_resync: nil} = state, {:versioned, {_epoch, rev}}) do
    handle_snapshot_change(state, rev)
  end

  defp apply_dirty_event(state, {:versioned, {_epoch, rev}}) do
    %{state | observed_rev: rev}
  end

  defp apply_dirty_event(state, {:check_snapshot, nil}) do
    mark_resync(state, :unavailable, nil)
  end

  defp apply_dirty_event(%{baseline: nil} = state, {:check_snapshot, {epoch, rev}}) do
    mark_resync(state, :initial, {epoch, rev})
  end

  defp apply_dirty_event(%{observed_epoch: obs_epoch} = state, {:check_snapshot, {epoch, rev}})
       when epoch != obs_epoch do
    mark_resync(state, :epoch_changed, {epoch, rev})
  end

  defp apply_dirty_event(%{observed_rev: obs_rev} = state, {:check_snapshot, {_epoch, rev}})
       when rev <= obs_rev do
    state
  end

  defp apply_dirty_event(%{pending_resync: nil} = state, {:check_snapshot, {_epoch, rev}}) do
    handle_snapshot_change(state, rev)
  end

  defp apply_dirty_event(state, {:check_snapshot, {_epoch, rev}}) do
    %{state | observed_rev: rev}
  end

  defp apply_dirty_event(state, {:dirty, _keys, nil}) do
    mark_resync(state, :unavailable, nil)
  end

  defp apply_dirty_event(%{baseline: nil} = state, {:dirty, _keys, {epoch, rev}}) do
    mark_resync(state, :initial, {epoch, rev})
  end

  defp apply_dirty_event(%{observed_epoch: obs_epoch} = state, {:dirty, _keys, {epoch, rev}})
       when epoch != obs_epoch do
    mark_resync(state, :epoch_changed, {epoch, rev})
  end

  defp apply_dirty_event(%{pending_resync: nil} = state, {:dirty, keys, _version}) do
    record_dirty_keys(state, keys, state.observed_epoch, state.observed_rev)
  end

  defp apply_dirty_event(state, {:dirty, _keys, {epoch, rev}}) do
    %{state | observed_epoch: epoch, observed_rev: rev}
  end

  defp apply_dirty_event(state, {:resync, reason, version}) do
    mark_resync(state, reason, version)
  end

  @spec mark_resync(state(), resync_reason(), version() | nil) :: state()
  defp mark_resync(state, reason, nil) do
    %{state | pending_resync: reason, dirty_ids: MapSet.new()}
  end

  defp mark_resync(state, reason, {epoch, rev}) do
    %{
      state
      | pending_resync: reason,
        dirty_ids: MapSet.new(),
        observed_epoch: epoch,
        observed_rev: rev
    }
  end

  @spec handle_snapshot_change(state(), non_neg_integer()) :: state()
  defp handle_snapshot_change(%{in_flight: nil, baseline: baseline} = state, event_rev) do
    deliver_diff_result(
      state,
      state.adapter.diff_or_delta(baseline, :all, state.adapter_state),
      event_rev
    )
  end

  defp handle_snapshot_change(%{baseline: baseline} = state, event_rev) do
    case state.adapter.diff_or_delta(baseline, :dirty_only, state.adapter_state) do
      :unavailable ->
        %{state | pending_resync: :unavailable, dirty_ids: MapSet.new(), observed_rev: event_rev}

      {:resync, reason, version} ->
        mark_resync(state, reason, version || {state.observed_epoch, event_rev})

      {:dirty, changed_keys, {epoch, rev}} ->
        if epoch != baseline.epoch do
          mark_resync(state, :epoch_changed, {epoch, rev})
        else
          record_dirty_keys(state, changed_keys, epoch, rev)
        end

      {:unchanged, {epoch, rev}} ->
        %{state | observed_epoch: epoch, observed_rev: rev}

      {:snapshot, snapshot, next_baseline} ->
        deliver_snapshot(state, snapshot, next_baseline)

      {:delta, delta, next_baseline} ->
        deliver_delta(state, delta, next_baseline)
    end
  end

  @spec record_dirty_keys(
          state(),
          MapSet.t(term()),
          pos_integer() | nil,
          non_neg_integer() | nil
        ) :: state()
  defp record_dirty_keys(state, changed_keys, epoch, rev) do
    dirty_ids = MapSet.union(state.dirty_ids, changed_keys)

    if MapSet.size(dirty_ids) > state.max_dirty_ids do
      %{
        state
        | pending_resync: :dirty_threshold,
          dirty_ids: MapSet.new(),
          observed_epoch: epoch,
          observed_rev: rev
      }
    else
      %{state | dirty_ids: dirty_ids, observed_epoch: epoch, observed_rev: rev}
    end
  end

  @spec maybe_flush(state()) :: state()
  defp maybe_flush(%{in_flight: nil, pending_resync: nil, dirty_ids: dirty_ids} = state) do
    if MapSet.size(dirty_ids) == 0 do
      state
    else
      send_delta_or_snapshot(state)
    end
  end

  defp maybe_flush(%{in_flight: nil} = state) do
    send_snapshot(state, state.pending_resync)
  end

  defp maybe_flush(state), do: state

  @spec send_snapshot(state(), resync_reason()) :: state()
  defp send_snapshot(state, reason) do
    case state.adapter.snapshot(state.adapter_state, reason) do
      nil ->
        %{state | in_flight: nil, dirty_ids: MapSet.new(), pending_resync: :unavailable}

      {snapshot, baseline} ->
        deliver_snapshot(state, snapshot, baseline)
    end
  end

  @spec send_delta_or_snapshot(state()) :: state()
  defp send_delta_or_snapshot(%{baseline: nil} = state), do: send_snapshot(state, :initial)

  defp send_delta_or_snapshot(%{baseline: baseline, dirty_ids: dirty_ids} = state) do
    deliver_diff_result(
      state,
      state.adapter.diff_or_delta(baseline, dirty_ids, state.adapter_state),
      state.observed_rev
    )
  end

  @spec deliver_diff_result(state(), diff_result(), non_neg_integer() | nil) :: state()
  defp deliver_diff_result(state, :unavailable, _event_rev) do
    %{state | in_flight: nil, dirty_ids: MapSet.new(), pending_resync: :unavailable}
  end

  defp deliver_diff_result(state, {:resync, reason, version}, _event_rev) do
    state
    |> mark_resync(reason, version)
    |> send_snapshot(reason)
  end

  defp deliver_diff_result(state, {:unchanged, {epoch, rev}}, _event_rev) do
    %{
      state
      | in_flight: nil,
        dirty_ids: MapSet.new(),
        observed_epoch: epoch,
        observed_rev: rev
    }
  end

  defp deliver_diff_result(state, {:snapshot, snapshot, next_baseline}, _event_rev) do
    deliver_snapshot(state, snapshot, next_baseline)
  end

  defp deliver_diff_result(state, {:delta, delta, next_baseline}, _event_rev) do
    deliver_delta(state, delta, next_baseline)
  end

  defp deliver_diff_result(state, {:dirty, changed_keys, {epoch, rev}}, _event_rev) do
    state
    |> record_dirty_keys(changed_keys, epoch, rev)
    |> maybe_flush()
  end

  @spec deliver_delta(state(), delta(), baseline()) :: state()
  defp deliver_delta(state, {epoch, rev, upserts, deleted_ids} = delta, next_baseline) do
    cond do
      upserts == [] and deleted_ids == [] ->
        %{
          state
          | in_flight: nil,
            dirty_ids: MapSet.new(),
            observed_epoch: epoch,
            observed_rev: rev
        }

      length(upserts) + length(deleted_ids) > state.max_dirty_ids ->
        send_snapshot(state, :dirty_threshold)

      true ->
        send(state.subscriber, {state.delta_tag, state.ref, delta})

        %{
          state
          | baseline: next_baseline,
            in_flight: {:delta, epoch, rev},
            dirty_ids: MapSet.new(),
            observed_epoch: epoch,
            observed_rev: rev
        }
    end
  end

  @spec deliver_snapshot(state(), snapshot(), baseline()) :: state()
  defp deliver_snapshot(state, {epoch, rev, _entries} = snapshot, next_baseline) do
    send(state.subscriber, {state.snapshot_tag, state.ref, snapshot})

    %{
      state
      | baseline: next_baseline,
        in_flight: {:snapshot, epoch, rev},
        dirty_ids: MapSet.new(),
        pending_resync: nil,
        observed_epoch: epoch,
        observed_rev: rev
    }
  end
end
