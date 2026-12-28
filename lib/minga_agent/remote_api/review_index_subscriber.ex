defmodule MingaAgent.RemoteAPI.ReviewIndexSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `Minga.Session.ReviewIndex` for one project root.

  Implemented as a `MingaAgent.RemoteAPI.StoreSubscriber` adapter backed by `ReviewIndex.snapshot/2` and `:review_index_changed` events.
  """

  @behaviour MingaAgent.RemoteAPI.StoreSubscriber

  alias Minga.Events
  alias Minga.Session.ReviewIndex
  alias Minga.Session.ReviewIndex.ChangedEvent
  alias MingaAgent.RemoteAPI.StoreSubscriber

  @typedoc "Opaque handle returned by `start/2` and accepted by `MingaAgent.RemoteAPI.ack_review_index/3`, `resync_review_index/1`, and `unsubscribe_review_index/1`."
  @type subscription :: StoreSubscriber.subscription()

  @typedoc "Snapshot of unreviewed project file paths in sorted order."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), files :: [String.t()]}

  @typedoc "Compact delta listing added and removed unreviewed file paths."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), added :: [String.t()],
           removed :: [String.t()]}

  @typep adapter_state :: %{
           root: String.t(),
           events_registry: Events.registry(),
           review_index_opts: [ReviewIndex.option()]
         }

  @doc "Starts an unlinked review-index subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) and root != "" ->
        adapter_state = %{
          root: Path.expand(root),
          events_registry: Keyword.get(opts, :events_registry, Events.default_registry()),
          review_index_opts: Keyword.get(opts, :review_index_opts, [])
        }

        StoreSubscriber.start(__MODULE__, subscriber, adapter_state, opts)

      _invalid ->
        {:error, :invalid_root}
    end
  end

  # ── StoreSubscriber callbacks ──────────────────────────────────────────────

  @impl StoreSubscriber
  @spec message_tags() :: {:remote_review_index_snapshot, :remote_review_index_delta}
  def message_tags, do: {:remote_review_index_snapshot, :remote_review_index_delta}

  @impl StoreSubscriber
  @spec subscribe_events(adapter_state()) :: :ok
  def subscribe_events(state) do
    Events.subscribe(:review_index_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec unsubscribe_events(adapter_state()) :: :ok
  def unsubscribe_events(state) do
    Events.unsubscribe(:review_index_changed, state.events_registry)
  end

  @impl StoreSubscriber
  @spec snapshot(adapter_state(), StoreSubscriber.resync_reason()) ::
          {snapshot(), StoreSubscriber.baseline()} | nil
  def snapshot(state, _reason) do
    case ReviewIndex.snapshot(state.root, state.review_index_opts) do
      nil ->
        nil

      {{epoch, rev}, files} ->
        {{epoch, rev, files}, build_baseline(epoch, rev, files)}
    end
  end

  @impl StoreSubscriber
  @spec extract_dirty_keys(term(), adapter_state()) :: StoreSubscriber.dirty_event()
  def extract_dirty_keys(
        {:minga_event, :review_index_changed, %ChangedEvent{root: root}},
        %{root: root} = state
      ) do
    {:check_snapshot, ReviewIndex.version(state.root, state.review_index_opts)}
  end

  def extract_dirty_keys(_event, _state), do: :ignore

  @impl StoreSubscriber
  @spec diff_or_delta(
          StoreSubscriber.baseline(),
          StoreSubscriber.diff_mode(),
          adapter_state()
        ) :: StoreSubscriber.diff_result()
  def diff_or_delta(baseline, :dirty_only, state) do
    case ReviewIndex.snapshot(state.root, state.review_index_opts) do
      nil ->
        :unavailable

      {{epoch, rev}, _files} when epoch != baseline.epoch ->
        {:resync, :epoch_changed, {epoch, rev}}

      {{epoch, rev}, files} ->
        changed = MapSet.symmetric_difference(baseline.data, MapSet.new(files))
        {:dirty, changed, {epoch, rev}}
    end
  end

  def diff_or_delta(baseline, _dirty_keys, state) do
    case ReviewIndex.snapshot(state.root, state.review_index_opts) do
      nil ->
        :unavailable

      {{epoch, rev}, files} when epoch != baseline.epoch ->
        {:snapshot, {epoch, rev, files}, build_baseline(epoch, rev, files)}

      {{epoch, rev}, files} ->
        next_set = MapSet.new(files)
        added = next_set |> MapSet.difference(baseline.data) |> Enum.sort()
        removed = baseline.data |> MapSet.difference(next_set) |> Enum.sort()

        if added == [] and removed == [] do
          {:unchanged, {epoch, rev}}
        else
          {:delta, {epoch, rev, added, removed}, %{epoch: epoch, rev: rev, data: next_set}}
        end
    end
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec build_baseline(pos_integer(), non_neg_integer(), [String.t()]) ::
          StoreSubscriber.baseline()
  defp build_baseline(epoch, rev, files) do
    %{epoch: epoch, rev: rev, data: MapSet.new(files)}
  end
end
