defmodule MingaAgent.RemoteAPI.GitTrackerSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `Minga.Git.Tracker`.

  Implemented as a `MingaAgent.RemoteAPI.StoreSubscriber` adapter backed by `Minga.Git.Tracker.snapshot/1` and `:git_tracker_changed` events.
  """

  @behaviour MingaAgent.RemoteAPI.StoreSubscriber

  alias Minga.Events
  alias Minga.Events.GitTrackerChangedEvent
  alias Minga.Git.Tracker
  alias MingaAgent.RemoteAPI.StoreSubscriber

  @typedoc "Opaque handle returned by `start/2` and accepted by `MingaAgent.RemoteAPI.ack_git_tracker/3`, `resync_git_tracker/1`, and `unsubscribe_git_tracker/1`."
  @type subscription :: StoreSubscriber.subscription()

  @typedoc "Tracked buffer-to-git-buffer mapping pair."
  @type entry :: {pid(), pid()}

  @typedoc "Snapshot of tracked buffer mappings sorted by buffer PID."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), entries :: [entry()]}

  @typedoc "Compact delta listing upserted buffer mappings and removed buffer PIDs."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), upserts :: [entry()],
           deleted_pids :: [pid()]}

  @typep adapter_state :: %{
           registry_table: atom(),
           events_registry: Events.registry()
         }

  @doc "Starts an unlinked git-tracker subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    adapter_state = %{
      registry_table: Keyword.get(opts, :registry_table, Tracker.Registry),
      events_registry: Keyword.get(opts, :events_registry, Events.default_registry())
    }

    StoreSubscriber.start(__MODULE__, subscriber, adapter_state, opts)
  end

  # ── StoreSubscriber callbacks ──────────────────────────────────────────────

  @impl StoreSubscriber
  @spec message_tags() :: {:remote_git_tracker_snapshot, :remote_git_tracker_delta}
  def message_tags, do: {:remote_git_tracker_snapshot, :remote_git_tracker_delta}

  @impl StoreSubscriber
  @spec subscribe_events(adapter_state()) :: :ok
  def subscribe_events(state) do
    Events.subscribe(:git_tracker_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec unsubscribe_events(adapter_state()) :: :ok
  def unsubscribe_events(state) do
    Events.unsubscribe(:git_tracker_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec snapshot(adapter_state(), StoreSubscriber.resync_reason()) ::
          {snapshot(), StoreSubscriber.baseline()} | nil
  def snapshot(state, _reason) do
    case Tracker.snapshot(state.registry_table) do
      nil ->
        nil

      {{epoch, rev}, entries} ->
        {{epoch, rev, entries}, build_baseline(epoch, rev, entries)}
    end
  end

  @impl StoreSubscriber
  @spec extract_dirty_keys(term(), adapter_state()) :: StoreSubscriber.dirty_event()
  def extract_dirty_keys(
        {:minga_event, :git_tracker_changed, %GitTrackerChangedEvent{version: version}},
        _state
      ) do
    {:versioned, version}
  end

  def extract_dirty_keys(_event, _state), do: :ignore

  @impl StoreSubscriber
  @spec diff_or_delta(
          StoreSubscriber.baseline(),
          StoreSubscriber.diff_mode(),
          adapter_state()
        ) :: StoreSubscriber.diff_result()
  def diff_or_delta(baseline, :dirty_only, state) do
    case Tracker.snapshot(state.registry_table) do
      nil ->
        :unavailable

      {{epoch, rev}, _entries} when epoch != baseline.epoch ->
        {:resync, :epoch_changed, {epoch, rev}}

      {{epoch, rev}, entries} ->
        changed = dirty_pids_since(baseline.data, Map.new(entries))
        {:dirty, changed, {epoch, rev}}
    end
  end

  def diff_or_delta(baseline, _dirty_keys, state) do
    case Tracker.snapshot(state.registry_table) do
      nil ->
        :unavailable

      {{epoch, rev}, entries} when epoch != baseline.epoch ->
        {:snapshot, {epoch, rev, entries}, build_baseline(epoch, rev, entries)}

      {{epoch, rev}, entries} ->
        {upserts, deleted_pids} = diff_entries(baseline.data, entries)

        if upserts == [] and deleted_pids == [] do
          {:unchanged, {epoch, rev}}
        else
          {:delta, {epoch, rev, upserts, deleted_pids}, build_baseline(epoch, rev, entries)}
        end
    end
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec build_baseline(pos_integer(), non_neg_integer(), [entry()]) :: StoreSubscriber.baseline()
  defp build_baseline(epoch, rev, entries) do
    %{epoch: epoch, rev: rev, data: Map.new(entries)}
  end

  @spec dirty_pids_since(%{pid() => pid()}, %{pid() => pid()}) :: MapSet.t(pid())
  defp dirty_pids_since(prev_map, next_map) do
    changed =
      Enum.reduce(next_map, MapSet.new(), fn {buf, git}, acc ->
        if Map.get(prev_map, buf) != git, do: MapSet.put(acc, buf), else: acc
      end)

    Enum.reduce(prev_map, changed, fn {buf, _git}, acc ->
      if Map.has_key?(next_map, buf), do: acc, else: MapSet.put(acc, buf)
    end)
  end

  @spec diff_entries(%{pid() => pid()}, [entry()]) :: {[entry()], [pid()]}
  defp diff_entries(prev_map, next_entries) do
    upserts =
      Enum.filter(next_entries, fn {buf, git} ->
        Map.get(prev_map, buf) != git
      end)

    next_keys = MapSet.new(next_entries, &elem(&1, 0))

    deleted_pids =
      prev_map
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(next_keys, &1))
      |> Enum.sort()

    {upserts, deleted_pids}
  end
end
