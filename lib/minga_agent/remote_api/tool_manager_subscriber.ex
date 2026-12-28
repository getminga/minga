defmodule MingaAgent.RemoteAPI.ToolManagerSubscriber do
  @moduledoc """
  Per-subscriber credit-gated relay that keeps a remote client synchronized with `Minga.Tool.Manager`.

  Implemented as a `MingaAgent.RemoteAPI.StoreSubscriber` adapter backed by `Minga.Tool.Manager.snapshot/1` and the `Minga.Tool.Manager` lifecycle event topics.
  """

  @behaviour MingaAgent.RemoteAPI.StoreSubscriber

  alias Minga.Events
  alias Minga.Tool.Manager
  alias MingaAgent.RemoteAPI.StoreSubscriber

  @topics [
    :tool_install_started,
    :tool_install_progress,
    :tool_install_complete,
    :tool_install_failed,
    :tool_uninstall_complete,
    :tool_update_check_complete
  ]

  @typedoc "Opaque handle returned by `start/2` and accepted by `MingaAgent.RemoteAPI.ack_tool_manager/3`, `resync_tool_manager/1`, and `unsubscribe_tool_manager/1`."
  @type subscription :: StoreSubscriber.subscription()

  @typedoc "Snapshot of installed tools and valid cached updates sorted by tool name."
  @type snapshot ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), entries :: [Manager.tool_entry()]}

  @typedoc "Compact delta listing upserted tool entries and removed tool names."
  @type delta ::
          {epoch :: pos_integer(), rev :: non_neg_integer(), upserts :: [Manager.tool_entry()],
           deleted_names :: [atom()]}

  @typep adapter_state :: %{
           table: Manager.table(),
           events_registry: Events.registry()
         }

  @doc "Starts an unlinked tool-manager subscriber relay for `subscriber` and returns its initial snapshot."
  @spec start(pid(), keyword()) :: {:ok, subscription(), snapshot() | nil} | {:error, term()}
  def start(subscriber, opts \\ []) when is_pid(subscriber) and is_list(opts) do
    adapter_state = %{
      table: Keyword.get(opts, :table, Manager),
      events_registry: Keyword.get(opts, :events_registry, Events.default_registry())
    }

    StoreSubscriber.start(__MODULE__, subscriber, adapter_state, opts)
  end

  # ── StoreSubscriber callbacks ──────────────────────────────────────────────

  @impl StoreSubscriber
  @spec message_tags() :: {:remote_tool_manager_snapshot, :remote_tool_manager_delta}
  def message_tags, do: {:remote_tool_manager_snapshot, :remote_tool_manager_delta}

  @impl StoreSubscriber
  @spec subscribe_events(adapter_state()) :: :ok
  def subscribe_events(state) do
    Enum.each(@topics, &Events.subscribe(&1, state.events_registry))
    :ok
  end

  @impl StoreSubscriber
  @spec unsubscribe_events(adapter_state()) :: :ok
  def unsubscribe_events(state) do
    Enum.each(@topics, &Events.unsubscribe(&1, state.events_registry))
    :ok
  end

  @impl StoreSubscriber
  @spec snapshot(adapter_state(), StoreSubscriber.resync_reason()) ::
          {snapshot(), StoreSubscriber.baseline()} | nil
  def snapshot(state, _reason) do
    case Manager.snapshot(state.table) do
      nil ->
        nil

      {{epoch, rev}, entries} ->
        {{epoch, rev, entries}, build_baseline(epoch, rev, entries)}
    end
  end

  @impl StoreSubscriber
  @spec extract_dirty_keys(term(), adapter_state()) :: StoreSubscriber.dirty_event()
  def extract_dirty_keys({:minga_event, topic, _payload}, state) when topic in @topics do
    {:check_snapshot, Manager.version(state.table)}
  end

  def extract_dirty_keys(_event, _state), do: :ignore

  @impl StoreSubscriber
  @spec diff_or_delta(
          StoreSubscriber.baseline(),
          StoreSubscriber.diff_mode(),
          adapter_state()
        ) :: StoreSubscriber.diff_result()
  def diff_or_delta(baseline, :dirty_only, state) do
    case Manager.snapshot(state.table) do
      nil ->
        :unavailable

      {{epoch, rev}, _entries} when epoch != baseline.epoch ->
        {:resync, :epoch_changed, {epoch, rev}}

      {{epoch, rev}, entries} ->
        changed = dirty_names_since(baseline.data, index_entries(entries))
        {:dirty, changed, {epoch, rev}}
    end
  end

  def diff_or_delta(baseline, _dirty_keys, state) do
    case Manager.snapshot(state.table) do
      nil ->
        :unavailable

      {{epoch, rev}, entries} when epoch != baseline.epoch ->
        {:snapshot, {epoch, rev, entries}, build_baseline(epoch, rev, entries)}

      {{epoch, rev}, entries} ->
        {upserts, deleted_names} = diff_entries(baseline.data, entries)

        if upserts == [] and deleted_names == [] do
          {:unchanged, {epoch, rev}}
        else
          {:delta, {epoch, rev, upserts, deleted_names}, build_baseline(epoch, rev, entries)}
        end
    end
  end

  # ── Internal ───────────────────────────────────────────────────────────────

  @spec build_baseline(pos_integer(), non_neg_integer(), [Manager.tool_entry()]) ::
          StoreSubscriber.baseline()
  defp build_baseline(epoch, rev, entries) do
    %{epoch: epoch, rev: rev, data: index_entries(entries)}
  end

  @spec index_entries([Manager.tool_entry()]) :: %{atom() => Manager.tool_entry()}
  defp index_entries(entries) do
    Map.new(entries, fn %{name: name} = entry -> {name, entry} end)
  end

  @spec dirty_names_since(%{atom() => Manager.tool_entry()}, %{atom() => Manager.tool_entry()}) ::
          MapSet.t(atom())
  defp dirty_names_since(prev_map, next_map) do
    changed =
      Enum.reduce(next_map, MapSet.new(), fn {name, entry}, acc ->
        if Map.get(prev_map, name) != entry, do: MapSet.put(acc, name), else: acc
      end)

    Enum.reduce(prev_map, changed, fn {name, _entry}, acc ->
      if Map.has_key?(next_map, name), do: acc, else: MapSet.put(acc, name)
    end)
  end

  @spec diff_entries(%{atom() => Manager.tool_entry()}, [Manager.tool_entry()]) ::
          {[Manager.tool_entry()], [atom()]}
  defp diff_entries(prev_map, next_entries) do
    upserts =
      Enum.filter(next_entries, fn %{name: name} = entry ->
        Map.get(prev_map, name) != entry
      end)

    next_names = MapSet.new(next_entries, & &1.name)

    deleted_names =
      prev_map
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(next_names, &1))
      |> Enum.sort()

    {upserts, deleted_names}
  end
end
