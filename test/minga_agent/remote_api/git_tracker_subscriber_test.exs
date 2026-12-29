defmodule MingaAgent.RemoteAPI.GitTrackerSubscriberTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Events.GitTrackerChangedEvent
  alias Minga.Git.Tracker
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI

  setup do
    id = System.unique_integer([:positive])
    events = :"git_sub_events_#{id}"
    table = :"git_sub_table_#{id}"
    name = :"git_sub_tracker_#{id}"

    start_supervised!({Events, name: events}, id: {:events, id})

    child_spec = {Tracker, [name: name, events_registry: events, registry_table: table]}

    sup =
      start_supervised!(%{
        id: {:tracker_sup, id},
        start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
      })

    %{events: events, table: table, name: name, sup: sup}
  end

  defp subscribe(ctx, extra_opts \\ []) do
    opts =
      [registry_table: ctx.table, events_registry: ctx.events]
      |> Keyword.merge(extra_opts)

    RemoteAPI.subscribe_git_tracker(self(), opts)
  end

  defp fake_pid do
    spawn(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  test "returns nil when unavailable and pushes snapshot once tracker publishes" do
    id = System.unique_integer([:positive])
    events = :"git_delayed_events_#{id}"
    table = :"git_delayed_table_#{id}"
    name = :"git_delayed_tracker_#{id}"
    start_supervised!({Events, name: events}, id: {:delayed_events, id})

    assert {:ok, %{ref: ref} = sub, nil} =
             RemoteAPI.subscribe_git_tracker(self(),
               registry_table: table,
               events_registry: events
             )

    on_exit(fn -> RemoteAPI.unsubscribe_git_tracker(sub) end)

    start_supervised!({Tracker, name: name, events_registry: events, registry_table: table},
      id: {:delayed_tracker, id}
    )

    # Wait past the initial startup broadcast triggered by Tracker.init/1.
    assert_receive {:remote_git_tracker_snapshot, ^ref, {epoch, 1, []}}
    assert epoch > 0
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch, 1)

    b1 = fake_pid()
    g1 = fake_pid()

    on_exit(fn ->
      send(b1, :stop)
      send(g1, :stop)
    end)

    true = GenServer.call(name, {:put_mapping, b1, g1})

    assert_receive {:remote_git_tracker_delta, ^ref, {^epoch, 2, [{^b1, ^g1}], []}}
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch, 2)
  end

  test "streams put/remove deltas, enforces credit gating, and coalesces updates", ctx do
    b1 = fake_pid()
    b2 = fake_pid()
    g1 = fake_pid()
    g2 = fake_pid()
    on_exit(fn -> Enum.each([b1, b2, g1, g2], &send(&1, :stop)) end)

    true = GenServer.call(ctx.name, {:put_mapping, b1, g1})
    assert {:ok, %{ref: ref} = sub, {epoch, rev1, [{^b1, ^g1}]}} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_git_tracker(sub) end)

    true = GenServer.call(ctx.name, {:put_mapping, b2, g2})
    assert_receive {:remote_git_tracker_delta, ^ref, {^epoch, rev2, [{^b2, ^g2}], []}}
    assert rev2 > rev1

    hook = HandledObserver.observe(sub.pid)
    true = GenServer.call(ctx.name, {:put_mapping, b1, g2})
    true = GenServer.call(ctx.name, {:remove_mapping, b2})
    {^epoch, rev3} = Tracker.version(ctx.table)

    assert_receive {:handled, _,
                    {:minga_event, :git_tracker_changed,
                     %GitTrackerChangedEvent{version: {^epoch, ^rev3}}}, _}

    HandledObserver.unobserve(sub.pid, hook)
    refute_received {:remote_git_tracker_delta, _, _}

    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch, rev2)
    assert_receive {:remote_git_tracker_delta, ^ref, {^epoch, ^rev3, [{^b1, ^g2}], [^b2]}}
  end

  test "resyncs on revision gap, dirty overflow, fresh epoch, stale ack, and cleans up on crash",
       ctx do
    b1 = fake_pid()
    g1 = fake_pid()

    on_exit(fn ->
      send(b1, :stop)
      send(g1, :stop)
    end)

    true = GenServer.call(ctx.name, {:put_mapping, b1, g1})

    assert {:ok, %{ref: ref} = sub, {epoch1, rev1, [{^b1, ^g1}]}} =
             subscribe(ctx, max_dirty_ids: 2)

    on_exit(fn -> RemoteAPI.unsubscribe_git_tracker(sub) end)

    # Stale ack while idle triggers snapshot resync.
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch1, 0)
    assert_receive {:remote_git_tracker_snapshot, ^ref, {^epoch1, ^rev1, [{^b1, ^g1}]}}
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch1, rev1)

    # Revision gap triggers snapshot resync.
    Events.broadcast(
      :git_tracker_changed,
      %GitTrackerChangedEvent{version: {epoch1, rev1 + 5}},
      ctx.events
    )

    assert_receive {:remote_git_tracker_snapshot, ^ref, {^epoch1, ^rev1, [{^b1, ^g1}]}}
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch1, rev1)

    # Dirty threshold overflow (> 2) triggers snapshot resync.
    b2 = fake_pid()
    on_exit(fn -> send(b2, :stop) end)
    true = GenServer.call(ctx.name, {:put_mapping, b2, g1})
    assert_receive {:remote_git_tracker_delta, ^ref, {^epoch1, rev2, [{^b2, ^g1}], []}}

    extras =
      for _ <- 1..3 do
        p = fake_pid()
        on_exit(fn -> send(p, :stop) end)
        p
      end

    hook = HandledObserver.observe(sub.pid)
    Enum.each(extras, fn p -> true = GenServer.call(ctx.name, {:put_mapping, p, g1}) end)
    {^epoch1, rev3} = Tracker.version(ctx.table)

    assert_receive {:handled, _,
                    {:minga_event, :git_tracker_changed,
                     %GitTrackerChangedEvent{version: {^epoch1, ^rev3}}}, _}

    HandledObserver.unobserve(sub.pid, hook)

    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch1, rev2)
    assert_receive {:remote_git_tracker_snapshot, ^ref, {^epoch1, ^rev3, entries}}
    assert entries == Enum.sort([{b1, g1}, {b2, g1} | Enum.map(extras, &{&1, g1})])
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch1, rev3)

    # Restart yields fresh empty snapshot immediately with no subsequent mutation.
    assert :ok = Supervisor.terminate_child(ctx.sup, Tracker)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Tracker)

    assert_receive {:remote_git_tracker_snapshot, ^ref, {epoch2, 1, []}}
    assert epoch2 != epoch1
    assert :ok = RemoteAPI.ack_git_tracker(sub, epoch2, 1)

    # Unsubscribe and crash cleanup empty the Events registry.
    RemoteAPI.unsubscribe_git_tracker(sub)
    mon1 = Process.monitor(sub.pid)
    assert_receive {:DOWN, ^mon1, :process, _, :normal}
    assert Registry.lookup(ctx.events, :git_tracker_changed) == []

    {client, client_ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, sub2, _snap} =
             RemoteAPI.subscribe_git_tracker(client,
               registry_table: ctx.table,
               events_registry: ctx.events
             )

    mon2 = Process.monitor(sub2.pid)
    send(client, :stop)
    assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    assert_receive {:DOWN, ^mon2, :process, _, :normal}
    assert Registry.lookup(ctx.events, :git_tracker_changed) == []
  end

  test "reads atomic single-row snapshot matching version/1 without retry loops", ctx do
    b1 = fake_pid()
    g1 = fake_pid()

    on_exit(fn ->
      send(b1, :stop)
      send(g1, :stop)
    end)

    assert {{epoch, 1}, []} = Tracker.snapshot(ctx.table)
    assert {^epoch, 1} = Tracker.version(ctx.table)

    true = GenServer.call(ctx.name, {:put_mapping, b1, g1})
    assert [{:snapshot, {^epoch, 2}, [{^b1, ^g1}]}] = :ets.lookup(ctx.table, :snapshot)
    assert {{^epoch, 2}, [{^b1, ^g1}]} = Tracker.snapshot(ctx.table)
    assert {^epoch, 2} = Tracker.version(ctx.table)
  end
end
