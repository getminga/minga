defmodule MingaAgent.RemoteAPI.CatalogSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `MingaAgent.SessionCatalog` (ADR-0013 Decision 7).

  Subscribing returns an initial `{epoch, rev, entries}` snapshot (or `nil` if the catalog has not published that directory yet). Subsequent mutations deliver compact `{epoch, rev, upserts, deleted_ids}` deltas to the subscriber PID while enforcing at most one message in flight at a time. Mutations arriving before the client calls `ack_catalog/3` coalesce their dirty session IDs into a single follow-up delta.

  On a fresh `epoch` (server or catalog restart), a revision gap, a dirty-ID set exceeding `:max_dirty_ids`, or a stale acknowledgement while idle, the relay automatically resyncs the subscriber with a fresh `{epoch, rev, entries}` snapshot. It monitors the subscriber PID across Erlang distribution so disconnected or crashed clients clean up their `Minga.Events` subscription automatically.
  """

  use GenServer

  alias Minga.Events
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore

  @default_max_dirty_ids 64

  @typedoc "Opaque handle returned by `start/2` and accepted by `ack/4`, `resync/1`, and `stop/1`."
  @type subscription :: %{pid: pid(), ref: reference()}

  @typedoc "Bounded catalog snapshot delivered on initial subscribe and resync."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(),
           entries :: [SessionStore.session_meta()]}

  @typedoc "Compact catalog delta delivered when sessions are saved, renamed, archived, or deleted."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(),
           upserts :: [SessionStore.session_meta()], deleted_ids :: [String.t()]}

  @typep sessions_map :: %{String.t() => SessionStore.session_meta()}
  @typep baseline :: %{
           epoch: pos_integer(),
           rev: non_neg_integer(),
           sessions: sessions_map()
         }
  @typep in_flight :: {:snapshot | :delta, pos_integer(), non_neg_integer()}
  @typep resync_reason ::
           :initial
           | :epoch_changed
           | :revision_gap
           | :dirty_threshold
           | :stale_ack
           | :unavailable

  @typep state :: %{
           subscriber: pid(),
           monitor: reference(),
           ref: reference(),
           config_dir: String.t() | nil,
           dir: String.t(),
           events_registry: Events.registry(),
           catalog_opts: keyword(),
           max_dirty_ids: pos_integer(),
           initial_delivered?: boolean(),
           baseline: baseline() | nil,
           in_flight: in_flight() | nil,
           dirty_ids: MapSet.t(String.t()),
           pending_resync: resync_reason() | nil,
           observed_epoch: pos_integer() | nil,
           observed_rev: non_neg_integer() | nil
         }

  @doc "Returns the default coalesced dirty-ID threshold before falling back to a full snapshot."
  @spec default_max_dirty_ids() :: pos_integer()
  def default_max_dirty_ids, do: @default_max_dirty_ids

  @doc "Starts an unlinked catalog subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    max_dirty_ids = Keyword.get(opts, :max_dirty_ids, @default_max_dirty_ids)
    last_epoch = Keyword.get(opts, :last_epoch)
    last_rev = Keyword.get(opts, :last_rev)

    with :ok <- validate_max_dirty_ids(max_dirty_ids),
         :ok <- validate_cursor(last_epoch, last_rev) do
      start_and_snapshot(subscriber, max_dirty_ids, opts)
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

  @doc "Stops a running catalog subscriber relay."
  @spec stop(subscription() | pid()) :: :ok
  def stop(%{pid: pid}) when is_pid(pid), do: stop(pid)

  def stop(pid) when is_pid(pid) do
    GenServer.cast(pid, :unsubscribe)
  end

  # ── GenServer ──────────────────────────────────────────────────────────────

  @impl GenServer
  @spec init({
          pid(),
          String.t() | nil,
          String.t(),
          reference(),
          pos_integer(),
          Events.registry(),
          keyword()
        }) :: {:ok, state()}
  def init({subscriber, config_dir, dir, sub_ref, max_dirty_ids, events_registry, catalog_opts}) do
    monitor = Process.monitor(subscriber)
    Events.subscribe(:session_catalog_changed, events_registry)

    {:ok,
     %{
       subscriber: subscriber,
       monitor: monitor,
       ref: sub_ref,
       config_dir: config_dir,
       dir: dir,
       events_registry: events_registry,
       catalog_opts: catalog_opts,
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
    {snapshot, next_state} = capture_baseline(state)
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
      {snapshot, next_state} = capture_baseline(state)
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
  def handle_info(
        {:minga_event, :session_catalog_changed, %ChangedEvent{dir: dir} = event},
        %{dir: dir, initial_delivered?: true} = state
      ) do
    next_state =
      state
      |> apply_catalog_event(event)
      |> maybe_flush()

    {:noreply, next_state}
  end

  def handle_info({:minga_event, :session_catalog_changed, _event}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{monitor: ref, subscriber: pid} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state) do
    Events.unsubscribe(:session_catalog_changed, state.events_registry)
    :ok
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec start_and_snapshot(pid(), pos_integer(), keyword()) ::
          {:ok, subscription(), snapshot() | nil} | {:error, term()}
  defp start_and_snapshot(subscriber, max_dirty_ids, opts) do
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    catalog_opts = Keyword.get(opts, :catalog_opts, [])
    config_dir = Keyword.get(opts, :config_dir)
    dir = SessionCatalog.normalize_dir(config_dir)
    sub_ref = make_ref()

    init_args =
      {subscriber, config_dir, dir, sub_ref, max_dirty_ids, events_registry, catalog_opts}

    with {:ok, pid} <- GenServer.start(__MODULE__, init_args) do
      fetch_initial_snapshot(pid, sub_ref)
    end
  end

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

  @spec capture_baseline(state()) :: {snapshot() | nil, state()}
  defp capture_baseline(state) do
    case snapshot_or_reconcile(state) do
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

      {epoch, rev, entries} ->
        next_state = %{
          state
          | baseline: build_baseline(epoch, rev, entries),
            in_flight: nil,
            dirty_ids: MapSet.new(),
            pending_resync: nil,
            observed_epoch: epoch,
            observed_rev: rev
        }

        {{epoch, rev, entries}, next_state}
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

  @spec apply_catalog_event(state(), ChangedEvent.t()) :: state()
  defp apply_catalog_event(%{baseline: nil} = state, %ChangedEvent{epoch: epoch, revision: rev}) do
    %{
      state
      | pending_resync: :initial,
        dirty_ids: MapSet.new(),
        observed_epoch: epoch,
        observed_rev: rev
    }
  end

  defp apply_catalog_event(
         %{observed_epoch: obs_epoch} = state,
         %ChangedEvent{epoch: epoch, revision: rev}
       )
       when epoch != obs_epoch do
    %{
      state
      | pending_resync: :epoch_changed,
        dirty_ids: MapSet.new(),
        observed_epoch: epoch,
        observed_rev: rev
    }
  end

  defp apply_catalog_event(
         %{observed_rev: obs_rev} = state,
         %ChangedEvent{revision: rev}
       )
       when rev <= obs_rev do
    state
  end

  defp apply_catalog_event(
         %{observed_rev: obs_rev} = state,
         %ChangedEvent{revision: rev}
       )
       when rev > obs_rev + 1 do
    %{
      state
      | pending_resync: :revision_gap,
        dirty_ids: MapSet.new(),
        observed_rev: rev
    }
  end

  defp apply_catalog_event(%{pending_resync: nil} = state, %ChangedEvent{revision: rev}) do
    record_dirty_from_snapshot(state, rev)
  end

  defp apply_catalog_event(state, %ChangedEvent{revision: rev}) do
    %{state | observed_rev: rev}
  end

  @spec record_dirty_from_snapshot(state(), non_neg_integer()) :: state()
  defp record_dirty_from_snapshot(%{baseline: baseline} = state, event_rev) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {nil, _entries} ->
        %{state | pending_resync: :unavailable, dirty_ids: MapSet.new(), observed_rev: event_rev}

      {{epoch, rev}, _entries} when epoch != baseline.epoch ->
        %{
          state
          | pending_resync: :epoch_changed,
            dirty_ids: MapSet.new(),
            observed_epoch: epoch,
            observed_rev: rev
        }

      {{epoch, rev}, entries} ->
        next_sessions = index_sessions(entries)
        changed = dirty_ids_since(baseline.sessions, next_sessions)
        dirty_ids = MapSet.union(state.dirty_ids, changed)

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
    send_snapshot(state)
  end

  defp maybe_flush(state), do: state

  @spec send_snapshot(state()) :: state()
  defp send_snapshot(state) do
    case snapshot_or_reconcile(state) do
      nil ->
        %{state | in_flight: nil, dirty_ids: MapSet.new(), pending_resync: :unavailable}

      {epoch, rev, entries} ->
        deliver_snapshot(state, epoch, rev, entries)
    end
  end

  @spec snapshot_or_reconcile(state()) :: snapshot() | nil
  defp snapshot_or_reconcile(state) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {{epoch, rev}, entries} -> {epoch, rev, entries}
      {nil, _entries} -> reconcile_if_running(state)
    end
  end

  @spec reconcile_if_running(state()) :: snapshot() | nil
  defp reconcile_if_running(state) do
    if SessionCatalog.running?(state.catalog_opts) do
      {{epoch, rev}, %{sessions: entries}} =
        SessionCatalog.reconcile(state.config_dir, state.catalog_opts)

      {epoch, rev, entries}
    else
      nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec send_delta_or_snapshot(state()) :: state()
  defp send_delta_or_snapshot(%{baseline: nil} = state), do: send_snapshot(state)

  defp send_delta_or_snapshot(%{baseline: baseline} = state) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {nil, _entries} ->
        %{state | in_flight: nil, dirty_ids: MapSet.new(), pending_resync: :unavailable}

      {{epoch, rev}, entries} when epoch != baseline.epoch ->
        deliver_snapshot(state, epoch, rev, entries)

      {{epoch, rev}, entries} ->
        deliver_diff(state, baseline, epoch, rev, entries)
    end
  end

  @spec deliver_diff(
          state(),
          baseline(),
          pos_integer(),
          non_neg_integer(),
          [SessionStore.session_meta()]
        ) :: state()
  defp deliver_diff(state, baseline, epoch, rev, entries) do
    {upserts, deleted_ids} = diff_sessions(baseline.sessions, entries)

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
        deliver_snapshot(state, epoch, rev, entries)

      true ->
        send(
          state.subscriber,
          {:remote_catalog_delta, state.ref, {epoch, rev, upserts, deleted_ids}}
        )

        %{
          state
          | baseline: build_baseline(epoch, rev, entries),
            in_flight: {:delta, epoch, rev},
            dirty_ids: MapSet.new(),
            observed_epoch: epoch,
            observed_rev: rev
        }
    end
  end

  @spec deliver_snapshot(
          state(),
          pos_integer(),
          non_neg_integer(),
          [SessionStore.session_meta()]
        ) :: state()
  defp deliver_snapshot(state, epoch, rev, entries) do
    send(state.subscriber, {:remote_catalog_snapshot, state.ref, {epoch, rev, entries}})

    %{
      state
      | baseline: build_baseline(epoch, rev, entries),
        in_flight: {:snapshot, epoch, rev},
        dirty_ids: MapSet.new(),
        pending_resync: nil,
        observed_epoch: epoch,
        observed_rev: rev
    }
  end

  @spec build_baseline(pos_integer(), non_neg_integer(), [SessionStore.session_meta()]) ::
          baseline()
  defp build_baseline(epoch, rev, entries) do
    %{epoch: epoch, rev: rev, sessions: index_sessions(entries)}
  end

  @spec index_sessions([SessionStore.session_meta()]) :: sessions_map()
  defp index_sessions(entries) do
    Map.new(entries, fn %{id: id} = meta -> {id, meta} end)
  end

  @spec dirty_ids_since(sessions_map(), sessions_map()) :: MapSet.t(String.t())
  defp dirty_ids_since(prev_sessions, next_sessions) do
    changed =
      Enum.reduce(next_sessions, MapSet.new(), fn {id, meta}, acc ->
        if Map.get(prev_sessions, id) != meta, do: MapSet.put(acc, id), else: acc
      end)

    Enum.reduce(prev_sessions, changed, fn {id, _meta}, acc ->
      if Map.has_key?(next_sessions, id), do: acc, else: MapSet.put(acc, id)
    end)
  end

  @spec diff_sessions(sessions_map(), [SessionStore.session_meta()]) ::
          {[SessionStore.session_meta()], [String.t()]}
  defp diff_sessions(prev_sessions, next_entries) do
    upserts =
      Enum.filter(next_entries, fn %{id: id} = meta ->
        Map.get(prev_sessions, id) != meta
      end)

    next_ids = MapSet.new(next_entries, & &1.id)

    deleted_ids =
      prev_sessions
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(next_ids, &1))
      |> Enum.sort()

    {upserts, deleted_ids}
  end
end
