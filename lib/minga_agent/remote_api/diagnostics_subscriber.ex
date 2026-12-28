defmodule MingaAgent.RemoteAPI.DiagnosticsSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `Minga.Diagnostics`.

  Implemented as a `MingaAgent.RemoteAPI.StoreSubscriber` adapter backed by `Diagnostics.snapshot_prefix/2`, `Diagnostics.snapshot/2`, `Diagnostics.version/1`, and `:diagnostics_updated` events. On deltas it reads only the dirty URIs rather than copying unchanged diagnostic lists.
  """

  @behaviour MingaAgent.RemoteAPI.StoreSubscriber

  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Events
  alias Minga.Events.DiagnosticsUpdatedEvent
  alias MingaAgent.RemoteAPI.StoreSubscriber

  @typedoc "Opaque handle returned by `start/2` and accepted by `MingaAgent.RemoteAPI.ack_diagnostics/3`, `resync_diagnostics/1`, and `unsubscribe_diagnostics/1`."
  @type subscription :: StoreSubscriber.subscription()

  @typedoc "Committed `{uri, diagnostics}` entry in sorted URI order."
  @type entry :: {Diagnostics.uri(), [Diagnostic.t()]}

  @typedoc "Snapshot of committed diagnostics under the subscribed URI prefix."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), entries :: [entry()]}

  @typedoc "Compact diagnostics delta listing upserted URI entries and cleared URIs."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), upserts :: [entry()],
           deleted_uris :: [Diagnostics.uri()]}

  @typep adapter_state :: %{
           server: GenServer.server(),
           uri_prefix: Diagnostics.uri() | nil,
           events_registry: Events.registry()
         }

  @doc "Starts an unlinked diagnostics subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    uri_prefix = Keyword.get(opts, :uri_prefix)

    if is_nil(uri_prefix) or is_binary(uri_prefix) do
      adapter_state = %{
        server: Keyword.get(opts, :server, Diagnostics),
        uri_prefix: uri_prefix,
        events_registry: Keyword.get(opts, :events_registry, Events.default_registry())
      }

      StoreSubscriber.start(__MODULE__, subscriber, adapter_state, opts)
    else
      {:error, :invalid_uri_prefix}
    end
  end

  # ── StoreSubscriber callbacks ──────────────────────────────────────────────

  @impl StoreSubscriber
  @spec message_tags() :: {:remote_diagnostics_snapshot, :remote_diagnostics_delta}
  def message_tags, do: {:remote_diagnostics_snapshot, :remote_diagnostics_delta}

  @impl StoreSubscriber
  @spec subscribe_events(adapter_state()) :: :ok
  def subscribe_events(state) do
    Events.subscribe(:diagnostics_updated, state.events_registry)
  end

  @impl StoreSubscriber
  @spec unsubscribe_events(adapter_state()) :: :ok
  def unsubscribe_events(state) do
    Events.unsubscribe(:diagnostics_updated, state.events_registry)
  end

  @impl StoreSubscriber
  @spec snapshot(adapter_state(), StoreSubscriber.resync_reason()) ::
          {snapshot(), StoreSubscriber.baseline()} | nil
  def snapshot(state, _reason) do
    case Diagnostics.snapshot_prefix(state.server, state.uri_prefix) do
      nil ->
        nil

      {{epoch, rev}, rows} ->
        {{epoch, rev, rows}, %{epoch: epoch, rev: rev, data: Map.new(rows)}}
    end
  end

  @impl StoreSubscriber
  @spec extract_dirty_keys(term(), adapter_state()) :: StoreSubscriber.dirty_event()
  def extract_dirty_keys(
        {:minga_event, :diagnostics_updated, %DiagnosticsUpdatedEvent{uri: uri}},
        state
      ) do
    if matches_prefix?(uri, state.uri_prefix) do
      {:dirty, MapSet.new([uri]), safe_version(state.server)}
    else
      :ignore
    end
  end

  def extract_dirty_keys(_event, _state), do: :ignore

  @impl StoreSubscriber
  @spec diff_or_delta(
          StoreSubscriber.baseline(),
          StoreSubscriber.diff_mode(),
          adapter_state()
        ) :: StoreSubscriber.diff_result()
  def diff_or_delta(baseline, %MapSet{} = dirty_uris, state) do
    read_dirty_delta(baseline, dirty_uris, state, 8)
  catch
    :exit, _reason -> :unavailable
  end

  def diff_or_delta(_baseline, _mode, state) do
    case snapshot(state, :manual) do
      nil -> :unavailable
      {snapshot, next_baseline} -> {:snapshot, snapshot, next_baseline}
    end
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec read_dirty_delta(
          StoreSubscriber.baseline(),
          MapSet.t(Diagnostics.uri()),
          adapter_state(),
          non_neg_integer()
        ) :: StoreSubscriber.diff_result()
  defp read_dirty_delta(_baseline, _dirty_uris, state, 0) do
    case snapshot(state, :manual) do
      nil -> :unavailable
      {snap, next_baseline} -> {:snapshot, snap, next_baseline}
    end
  end

  defp read_dirty_delta(baseline, dirty_uris, state, attempts_left) do
    case safe_version(state.server) do
      nil ->
        :unavailable

      {epoch, rev} when epoch != baseline.epoch ->
        {:resync, :epoch_changed, {epoch, rev}}

      {epoch, rev} = v1 ->
        {upserts, deleted_uris, next_data} =
          build_dirty_diff(baseline.data, dirty_uris, state.server)

        confirm_dirty_delta(baseline, dirty_uris, state, attempts_left, v1, {
          epoch,
          rev,
          upserts,
          deleted_uris,
          next_data
        })
    end
  end

  @spec confirm_dirty_delta(
          StoreSubscriber.baseline(),
          MapSet.t(Diagnostics.uri()),
          adapter_state(),
          non_neg_integer(),
          Diagnostics.version(),
          {pos_integer(), non_neg_integer(), [entry()], [Diagnostics.uri()],
           %{Diagnostics.uri() => [Diagnostic.t()]}}
        ) :: StoreSubscriber.diff_result()
  defp confirm_dirty_delta(
         baseline,
         dirty_uris,
         state,
         attempts_left,
         v1,
         {epoch, rev, upserts, deleted_uris, next_data}
       ) do
    case safe_version(state.server) do
      ^v1 ->
        finalize_dirty_delta(epoch, rev, upserts, deleted_uris, next_data)

      nil ->
        :unavailable

      _changed ->
        read_dirty_delta(baseline, dirty_uris, state, attempts_left - 1)
    end
  end

  @spec finalize_dirty_delta(
          pos_integer(),
          non_neg_integer(),
          [entry()],
          [Diagnostics.uri()],
          %{Diagnostics.uri() => [Diagnostic.t()]}
        ) :: StoreSubscriber.diff_result()
  defp finalize_dirty_delta(epoch, rev, [], [], _next_data), do: {:unchanged, {epoch, rev}}

  defp finalize_dirty_delta(epoch, rev, upserts, deleted_uris, next_data) do
    {:delta, {epoch, rev, upserts, deleted_uris}, %{epoch: epoch, rev: rev, data: next_data}}
  end

  @spec build_dirty_diff(
          %{Diagnostics.uri() => [Diagnostic.t()]},
          MapSet.t(Diagnostics.uri()),
          GenServer.server()
        ) :: {[entry()], [Diagnostics.uri()], %{Diagnostics.uri() => [Diagnostic.t()]}}
  defp build_dirty_diff(prev_data, dirty_uris, server) do
    {upserts, deleted, next_data} =
      dirty_uris
      |> Enum.sort()
      |> Enum.reduce({[], [], prev_data}, fn uri, acc ->
        accumulate_uri_diff(server, prev_data, uri, acc)
      end)

    {Enum.reverse(upserts), Enum.reverse(deleted), next_data}
  end

  @spec accumulate_uri_diff(
          GenServer.server(),
          %{Diagnostics.uri() => [Diagnostic.t()]},
          Diagnostics.uri(),
          {[entry()], [Diagnostics.uri()], %{Diagnostics.uri() => [Diagnostic.t()]}}
        ) :: {[entry()], [Diagnostics.uri()], %{Diagnostics.uri() => [Diagnostic.t()]}}
  defp accumulate_uri_diff(server, prev_data, uri, {up_acc, del_acc, data_acc}) do
    case Diagnostics.snapshot(server, uri) do
      {0, _empty} ->
        record_cleared_uri(prev_data, uri, up_acc, del_acc, data_acc)

      {_uri_rev, diags} ->
        record_updated_uri(prev_data, uri, diags, up_acc, del_acc, data_acc)
    end
  end

  @spec record_cleared_uri(
          %{Diagnostics.uri() => [Diagnostic.t()]},
          Diagnostics.uri(),
          [entry()],
          [Diagnostics.uri()],
          %{Diagnostics.uri() => [Diagnostic.t()]}
        ) :: {[entry()], [Diagnostics.uri()], %{Diagnostics.uri() => [Diagnostic.t()]}}
  defp record_cleared_uri(prev_data, uri, up_acc, del_acc, data_acc) do
    if Map.has_key?(prev_data, uri) do
      {up_acc, [uri | del_acc], Map.delete(data_acc, uri)}
    else
      {up_acc, del_acc, data_acc}
    end
  end

  @spec record_updated_uri(
          %{Diagnostics.uri() => [Diagnostic.t()]},
          Diagnostics.uri(),
          [Diagnostic.t()],
          [entry()],
          [Diagnostics.uri()],
          %{Diagnostics.uri() => [Diagnostic.t()]}
        ) :: {[entry()], [Diagnostics.uri()], %{Diagnostics.uri() => [Diagnostic.t()]}}
  defp record_updated_uri(prev_data, uri, diags, up_acc, del_acc, data_acc) do
    if Map.fetch(prev_data, uri) == {:ok, diags} do
      {up_acc, del_acc, data_acc}
    else
      {[{uri, diags} | up_acc], del_acc, Map.put(data_acc, uri, diags)}
    end
  end

  @spec safe_version(GenServer.server()) :: Diagnostics.version() | nil
  defp safe_version(server) do
    Diagnostics.version(server)
  catch
    :exit, _reason -> nil
  end

  @spec matches_prefix?(Diagnostics.uri(), Diagnostics.uri() | nil) :: boolean()
  defp matches_prefix?(_uri, nil), do: true

  defp matches_prefix?(uri, uri_prefix) do
    prefix = if String.ends_with?(uri_prefix, "/"), do: uri_prefix, else: uri_prefix <> "/"
    uri == uri_prefix or String.starts_with?(uri, prefix)
  end
end
