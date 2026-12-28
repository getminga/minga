defmodule MingaAgent.RemoteAPI.StoreSubscriberTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI.StoreSubscriber

  defmodule FakeStore do
    @moduledoc false
    use Agent

    @spec start_link(keyword()) :: Agent.on_start()
    def start_link(opts \\ []) do
      epoch = Keyword.get(opts, :epoch, 1)
      rev = Keyword.get(opts, :rev, 1)
      entries = Keyword.get(opts, :entries, %{})
      Agent.start_link(fn -> %{epoch: epoch, rev: rev, entries: entries} end)
    end

    @spec state(pid()) :: %{epoch: pos_integer(), rev: pos_integer(), entries: map()}
    def state(store), do: Agent.get(store, & &1)

    @spec put(pid(), term(), term(), Events.registry()) :: {pos_integer(), pos_integer()}
    def put(store, key, value, events) do
      version =
        Agent.get_and_update(store, fn %{epoch: epoch, rev: rev, entries: entries} = s ->
          next_rev = rev + 1
          {{epoch, next_rev}, %{s | rev: next_rev, entries: Map.put(entries, key, value)}}
        end)

      Events.broadcast(:fake_store_changed, %{version: version}, events)
      version
    end

    @spec delete(pid(), term(), Events.registry()) :: {pos_integer(), pos_integer()}
    def delete(store, key, events) do
      version =
        Agent.get_and_update(store, fn %{epoch: epoch, rev: rev, entries: entries} = s ->
          next_rev = rev + 1
          {{epoch, next_rev}, %{s | rev: next_rev, entries: Map.delete(entries, key)}}
        end)

      Events.broadcast(:fake_store_changed, %{version: version}, events)
      version
    end

    @spec bump_epoch(pid(), pos_integer(), map(), Events.registry()) ::
            {pos_integer(), pos_integer()}
    def bump_epoch(store, next_epoch, entries, events) do
      version = {next_epoch, 1}
      Agent.update(store, fn _ -> %{epoch: next_epoch, rev: 1, entries: entries} end)
      Events.broadcast(:fake_store_changed, %{version: version}, events)
      version
    end
  end

  defmodule FakeAdapter do
    @moduledoc false
    @behaviour StoreSubscriber

    @impl StoreSubscriber
    def message_tags, do: {:fake_snapshot, :fake_delta}

    @impl StoreSubscriber
    def subscribe_events(%{events: events}), do: Events.subscribe(:fake_store_changed, events)

    @impl StoreSubscriber
    def unsubscribe_events(%{events: events}), do: Events.unsubscribe(:fake_store_changed, events)

    @impl StoreSubscriber
    def snapshot(%{store: store}, _reason) do
      if Process.alive?(store) do
        %{epoch: epoch, rev: rev, entries: entries} = FakeStore.state(store)
        list = entries |> Enum.sort()
        {{epoch, rev, list}, %{epoch: epoch, rev: rev, data: entries}}
      end
    catch
      :exit, _ -> nil
    end

    @impl StoreSubscriber
    def extract_dirty_keys({:minga_event, :fake_store_changed, %{version: version}}, _state) do
      {:versioned, version}
    end

    def extract_dirty_keys(_event, _state), do: :ignore

    @impl StoreSubscriber
    def diff_or_delta(baseline, :dirty_only, %{store: store}) do
      %{epoch: epoch, rev: rev, entries: entries} = FakeStore.state(store)

      if epoch != baseline.epoch do
        {:resync, :epoch_changed, {epoch, rev}}
      else
        changed = diff_keys(baseline.data, entries)
        {:dirty, changed, {epoch, rev}}
      end
    end

    def diff_or_delta(baseline, _mode, %{store: store}) do
      %{epoch: epoch, rev: rev, entries: entries} = FakeStore.state(store)

      if epoch != baseline.epoch do
        list = entries |> Enum.sort()
        {:snapshot, {epoch, rev, list}, %{epoch: epoch, rev: rev, data: entries}}
      else
        upserts =
          entries
          |> Enum.filter(fn {k, v} -> Map.get(baseline.data, k) != v end)
          |> Enum.sort()

        deleted =
          baseline.data
          |> Map.keys()
          |> Enum.reject(&Map.has_key?(entries, &1))
          |> Enum.sort()

        if upserts == [] and deleted == [] do
          {:unchanged, {epoch, rev}}
        else
          {:delta, {epoch, rev, upserts, deleted}, %{epoch: epoch, rev: rev, data: entries}}
        end
      end
    end

    defp diff_keys(prev, next) do
      changed =
        Enum.reduce(next, MapSet.new(), fn {k, v}, acc ->
          if Map.get(prev, k) != v, do: MapSet.put(acc, k), else: acc
        end)

      Enum.reduce(prev, changed, fn {k, _v}, acc ->
        if Map.has_key?(next, k), do: acc, else: MapSet.put(acc, k)
      end)
    end
  end

  setup do
    id = System.unique_integer([:positive])
    events = :"store_sub_events_#{id}"
    start_supervised!({Events, name: events}, id: {:events, id})

    store =
      start_supervised!({FakeStore, [epoch: 10, rev: 1, entries: %{"a" => 1}]}, id: {:store, id})

    %{events: events, store: store, adapter_state: %{store: store, events: events}}
  end

  test "returns initial snapshot, enforces single in-flight credit gate, and coalesces deltas",
       %{events: events, store: store, adapter_state: adapter_state} do
    assert {:ok, %{ref: ref} = sub, {10, 1, [{"a", 1}]}} =
             StoreSubscriber.start(FakeAdapter, self(), adapter_state)

    on_exit(fn -> StoreSubscriber.stop(sub) end)

    FakeStore.put(store, "a", 2, events)
    assert_receive {:fake_delta, ^ref, {10, 2, [{"a", 2}], []}}

    hook = HandledObserver.observe(sub.pid)
    FakeStore.put(store, "a", 3, events)
    FakeStore.put(store, "b", 10, events)
    FakeStore.delete(store, "a", events)

    assert_receive {:handled, _, {:minga_event, :fake_store_changed, %{version: {10, 5}}}, _}
    HandledObserver.unobserve(sub.pid, hook)

    refute_received {:fake_delta, _, _}
    refute_received {:fake_snapshot, _, _}

    assert :ok = StoreSubscriber.ack(sub, 10, 2)
    assert_receive {:fake_delta, ^ref, {10, 5, [{"b", 10}], ["a"]}}
  end

  test "falls back to snapshot on epoch change, revision gap, dirty overflow, and stale ack",
       %{events: events, store: store, adapter_state: adapter_state} do
    assert {:ok, %{ref: ref} = sub, {10, 1, [{"a", 1}]}} =
             StoreSubscriber.start(FakeAdapter, self(), adapter_state, max_dirty_ids: 2)

    on_exit(fn -> StoreSubscriber.stop(sub) end)

    # Stale ack while idle triggers snapshot resync.
    assert :ok = StoreSubscriber.ack(sub, 10, 0)
    assert_receive {:fake_snapshot, ^ref, {10, 1, [{"a", 1}]}}
    assert :ok = StoreSubscriber.ack(sub, 10, 1)

    # Revision gap triggers snapshot resync.
    Events.broadcast(:fake_store_changed, %{version: {10, 9}}, events)
    assert_receive {:fake_snapshot, ^ref, {10, 1, [{"a", 1}]}}
    assert :ok = StoreSubscriber.ack(sub, 10, 1)

    # Single atomic jump or coalesced overflow > max_dirty_ids (2) triggers snapshot resync.
    FakeStore.put(store, "b", 2, events)
    assert_receive {:fake_delta, ^ref, {10, 2, [{"b", 2}], []}}

    hook = HandledObserver.observe(sub.pid)
    FakeStore.put(store, "c", 3, events)
    FakeStore.put(store, "d", 4, events)
    FakeStore.put(store, "e", 5, events)
    assert_receive {:handled, _, {:minga_event, :fake_store_changed, %{version: {10, 5}}}, _}
    HandledObserver.unobserve(sub.pid, hook)

    assert :ok = StoreSubscriber.ack(sub, 10, 2)
    assert_receive {:fake_snapshot, ^ref, {10, 5, entries}}
    assert entries == [{"a", 1}, {"b", 2}, {"c", 3}, {"d", 4}, {"e", 5}]
    assert :ok = StoreSubscriber.ack(sub, 10, 5)

    # Fresh epoch triggers snapshot resync.
    FakeStore.bump_epoch(store, 99, %{"fresh" => 1}, events)
    assert_receive {:fake_snapshot, ^ref, {99, 1, [{"fresh", 1}]}}
  end

  test "cleans up event subscription when subscriber crashes", %{
    events: events,
    adapter_state: adapter_state
  } do
    {client, client_ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, sub, {10, 1, [{"a", 1}]}} =
             StoreSubscriber.start(FakeAdapter, client, adapter_state)

    relay_mon = Process.monitor(sub.pid)
    send(client, :stop)
    assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    assert_receive {:DOWN, ^relay_mon, :process, _, :normal}
    assert Registry.lookup(events, :fake_store_changed) == []
  end
end
