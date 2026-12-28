defmodule MingaAgent.RemoteAPI.CatalogSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `MingaAgent.SessionCatalog` (ADR-0013 Decision 7).

  Implemented as a `MingaAgent.RemoteAPI.StoreSubscriber` adapter. Subscribing returns an initial `{epoch, rev, entries}` snapshot (or `nil` if the catalog has not published that directory yet). Subsequent mutations deliver compact `{epoch, rev, upserts, deleted_ids}` deltas to the subscriber PID while enforcing at most one message in flight at a time. Mutations arriving before the client calls `ack_catalog/3` coalesce their dirty session IDs into a single follow-up delta.

  On a fresh `epoch` (server or catalog restart), a revision gap, a dirty-ID set exceeding `:max_dirty_ids`, or a stale acknowledgement while idle, the relay automatically resyncs the subscriber with a fresh `{epoch, rev, entries}` snapshot. It monitors the subscriber PID across Erlang distribution so disconnected or crashed clients clean up their `Minga.Events` subscription automatically.
  """

  @behaviour MingaAgent.RemoteAPI.StoreSubscriber

  alias Minga.Events
  alias MingaAgent.RemoteAPI.StoreSubscriber
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore

  @typedoc "Opaque handle returned by `start/2` and accepted by `ack/3`, `resync/1`, and `stop/1`."
  @type subscription :: StoreSubscriber.subscription()

  @typedoc "Bounded catalog snapshot delivered on initial subscribe and resync."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(),
           entries :: [SessionStore.session_meta()]}

  @typedoc "Compact catalog delta delivered when sessions are saved, renamed, archived, or deleted."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(),
           upserts :: [SessionStore.session_meta()], deleted_ids :: [String.t()]}

  @typep sessions_map :: %{String.t() => SessionStore.session_meta()}
  @typep adapter_state :: %{
           config_dir: String.t() | nil,
           dir: String.t(),
           events_registry: Events.registry(),
           catalog_opts: keyword()
         }

  @doc "Returns the default coalesced dirty-ID threshold before falling back to a full snapshot."
  @spec default_max_dirty_ids() :: pos_integer()
  def default_max_dirty_ids, do: StoreSubscriber.default_max_dirty_ids()

  @doc "Starts an unlinked catalog subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    config_dir = Keyword.get(opts, :config_dir)

    adapter_state = %{
      config_dir: config_dir,
      dir: SessionCatalog.normalize_dir(config_dir),
      events_registry: Keyword.get(opts, :events_registry, Events.default_registry()),
      catalog_opts: Keyword.get(opts, :catalog_opts, [])
    }

    StoreSubscriber.start(__MODULE__, subscriber, adapter_state, opts)
  end

  @doc "Acknowledges delivery of `{epoch, rev}`, releasing credit and flushing any coalesced delta or resync snapshot."
  @spec ack(subscription() | pid(), pos_integer(), non_neg_integer()) ::
          :ok | {:error, :not_found | :invalid_subscription | :invalid_ack}
  def ack(subscription, epoch, rev), do: StoreSubscriber.ack(subscription, epoch, rev)

  @doc "Forces a synchronous full snapshot resync on an existing subscription, clearing any stalled credit gate."
  @spec resync(subscription() | pid()) ::
          {:ok, snapshot() | nil} | {:error, :not_found | :invalid_subscription}
  def resync(subscription), do: StoreSubscriber.resync(subscription)

  @doc "Stops a running catalog subscriber relay."
  @spec stop(subscription() | pid()) :: :ok
  def stop(subscription), do: StoreSubscriber.stop(subscription)

  # ── StoreSubscriber callbacks ──────────────────────────────────────────────

  @impl StoreSubscriber
  @spec message_tags() :: {:remote_catalog_snapshot, :remote_catalog_delta}
  def message_tags, do: {:remote_catalog_snapshot, :remote_catalog_delta}

  @impl StoreSubscriber
  @spec subscribe_events(adapter_state()) :: :ok
  def subscribe_events(state) do
    Events.subscribe(:session_catalog_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec unsubscribe_events(adapter_state()) :: :ok
  def unsubscribe_events(state) do
    Events.unsubscribe(:session_catalog_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec snapshot(adapter_state(), StoreSubscriber.resync_reason()) ::
          {snapshot(), StoreSubscriber.baseline()} | nil
  def snapshot(state, _reason) do
    case snapshot_or_reconcile(state) do
      nil ->
        nil

      {epoch, rev, entries} ->
        {{epoch, rev, entries}, build_baseline(epoch, rev, entries)}
    end
  end

  @impl StoreSubscriber
  @spec extract_dirty_keys(term(), adapter_state()) :: StoreSubscriber.dirty_event()
  def extract_dirty_keys(
        {:minga_event, :session_catalog_changed,
         %ChangedEvent{dir: dir, epoch: epoch, revision: rev}},
        %{dir: dir}
      ) do
    {:versioned, {epoch, rev}}
  end

  def extract_dirty_keys(_event, _state), do: :ignore

  @impl StoreSubscriber
  @spec diff_or_delta(
          StoreSubscriber.baseline(),
          StoreSubscriber.diff_mode(),
          adapter_state()
        ) :: StoreSubscriber.diff_result()
  def diff_or_delta(baseline, :dirty_only, state) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {nil, _entries} ->
        :unavailable

      {{epoch, rev}, _entries} when epoch != baseline.epoch ->
        {:resync, :epoch_changed, {epoch, rev}}

      {{epoch, rev}, entries} ->
        changed = dirty_ids_since(baseline.data, index_sessions(entries))
        {:dirty, changed, {epoch, rev}}
    end
  end

  def diff_or_delta(baseline, _dirty_keys, state) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {nil, _entries} ->
        :unavailable

      {{epoch, rev}, entries} when epoch != baseline.epoch ->
        {:snapshot, {epoch, rev, entries}, build_baseline(epoch, rev, entries)}

      {{epoch, rev}, entries} ->
        {upserts, deleted_ids} = diff_sessions(baseline.data, entries)

        if upserts == [] and deleted_ids == [] do
          {:unchanged, {epoch, rev}}
        else
          {:delta, {epoch, rev, upserts, deleted_ids}, build_baseline(epoch, rev, entries)}
        end
    end
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec snapshot_or_reconcile(adapter_state()) :: snapshot() | nil
  defp snapshot_or_reconcile(state) do
    case SessionCatalog.snapshot(state.config_dir, state.catalog_opts) do
      {{epoch, rev}, entries} -> {epoch, rev, entries}
      {nil, _entries} -> reconcile_if_running(state)
    end
  end

  @spec reconcile_if_running(adapter_state()) :: snapshot() | nil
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

  @spec build_baseline(pos_integer(), non_neg_integer(), [SessionStore.session_meta()]) ::
          StoreSubscriber.baseline()
  defp build_baseline(epoch, rev, entries) do
    %{epoch: epoch, rev: rev, data: index_sessions(entries)}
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
