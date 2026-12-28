defmodule MingaAgent.RemoteAPI.ReviewIndexSubscriberTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Session.ReviewIndex
  alias Minga.Session.ReviewIndex.ChangedEvent
  alias Minga.Session.Swap
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI

  setup do
    id = System.unique_integer([:positive])
    events = :"review_sub_events_#{id}"
    registry = :"review_sub_reg_#{id}"
    supervisor = :"review_sub_sup_#{id}"
    project = Minga.Test.TempDir.create!()
    swap_dir = Minga.Test.TempDir.create!()

    start_supervised!({Events, name: events}, id: {:events, id})
    start_supervised!({Registry, keys: :unique, name: registry}, id: {:reg, id})

    start_supervised!({DynamicSupervisor, name: supervisor, strategy: :one_for_one},
      id: {:sup, id}
    )

    opts = [
      registry: registry,
      supervisor: supervisor,
      events_registry: events,
      swap_opts: [swap_dir: swap_dir]
    ]

    %{
      project: project,
      swap_dir: swap_dir,
      events: events,
      registry: registry,
      supervisor: supervisor,
      opts: opts
    }
  end

  defp subscribe(ctx, extra_opts \\ []) do
    opts =
      [root: ctx.project, events_registry: ctx.events, review_index_opts: ctx.opts]
      |> Keyword.merge(extra_opts)

    RemoteAPI.subscribe_review_index(self(), opts)
  end

  defp write_review(swap_dir, file, unreviewed?) do
    review = %{
      kind: :clean,
      dirty: nil,
      saved: {:crypto.hash(:sha256, "bytes"), "committed review"},
      text: nil,
      unreviewed: unreviewed?,
      pending: nil
    }

    opts = [swap_dir: swap_dir, os_pid: 99_999, incarnation: 1, generation: 1, review: review]
    :ok = Swap.write(file, "", opts)
  end

  defp announce_saved(ctx, file) do
    :ok =
      Events.broadcast(:buffer_saved, %Events.BufferEvent{buffer: self(), path: file}, ctx.events)
  end

  defp wait_until_unregistered(registry, key) do
    timeout_ms = Application.fetch_env!(:ex_unit, :assert_receive_timeout)
    do_wait_unregistered(registry, key, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp do_wait_unregistered(registry, key, deadline_ms) do
    case Registry.lookup(registry, key) do
      [] ->
        :ok

      _entries ->
        if System.monotonic_time(:millisecond) >= deadline_ms do
          flunk("expected #{inspect(key)} to be unregistered from #{inspect(registry)}")
        else
          :erlang.yield()
          do_wait_unregistered(registry, key, deadline_ms)
        end
    end
  end

  test "validates :root and returns nil until ReviewIndex starts, then pushes snapshot", ctx do
    assert {:error, :invalid_root} = RemoteAPI.subscribe_review_index(self(), [])
    assert {:ok, %{ref: ref} = sub, nil} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_review_index(sub) end)

    file = Path.join(ctx.project, "a.ex")
    write_review(ctx.swap_dir, file, true)
    {:ok, _pid} = ReviewIndex.ensure_started(ctx.project, ctx.opts)

    # First wakeup comes from ReviewIndex.init/1 with {epoch, 1, []}; rebuild follows with [file].
    assert_receive {:remote_review_index_snapshot, ^ref, {epoch, 1, []}}
    assert epoch > 0
    assert :ok = RemoteAPI.ack_review_index(sub, epoch, 1)

    assert_receive {:remote_review_index_delta, ^ref, {^epoch, 2, [^file], []}}
    assert :ok = RemoteAPI.ack_review_index(sub, epoch, 2)
  end

  test "streams added and removed deltas, enforces credit gating, and coalesces changes", ctx do
    f1 = Path.join(ctx.project, "a.ex")
    f2 = Path.join(ctx.project, "b.ex")
    f3 = Path.join(ctx.project, "c.ex")
    write_review(ctx.swap_dir, f1, true)
    {:ok, index} = ReviewIndex.ensure_started(ctx.project, ctx.opts)
    _ = Call.state(index)

    assert {:ok, %{ref: ref} = sub, {epoch, rev1, [^f1]}} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_review_index(sub) end)

    write_review(ctx.swap_dir, f2, true)
    announce_saved(ctx, f2)
    assert_receive {:remote_review_index_delta, ^ref, {^epoch, rev2, [^f2], []}}
    assert rev2 > rev1

    # While rev2 is unacked, add f3 and remove f1; both coalesce into one delta on ack.
    hook = HandledObserver.observe(sub.pid)
    write_review(ctx.swap_dir, f3, true)
    announce_saved(ctx, f3)
    write_review(ctx.swap_dir, f1, false)
    announce_saved(ctx, f1)

    assert_receive {:handled, _, {:minga_event, :review_index_changed, %ChangedEvent{count: 2}},
                    _}

    HandledObserver.unobserve(sub.pid, hook)

    refute_received {:remote_review_index_delta, _, _}

    assert :ok = RemoteAPI.ack_review_index(sub, epoch, rev2)
    assert_receive {:remote_review_index_delta, ^ref, {^epoch, rev3, [^f3], [^f1]}}
    assert rev3 > rev2
  end

  test "resyncs on fresh epoch, dirty-threshold overflow, stale ack while idle, and cleans up on crash",
       ctx do
    f1 = Path.join(ctx.project, "a.ex")
    write_review(ctx.swap_dir, f1, true)
    {:ok, index} = ReviewIndex.ensure_started(ctx.project, ctx.opts)
    _ = Call.state(index)

    assert {:ok, %{ref: ref} = sub, {epoch1, rev1, [^f1]}} = subscribe(ctx, max_dirty_ids: 2)
    on_exit(fn -> RemoteAPI.unsubscribe_review_index(sub) end)

    # Other project event is ignored.
    Events.broadcast(
      :review_index_changed,
      %ChangedEvent{root: "/other/project", count: 1},
      ctx.events
    )

    Call.state(sub.pid)
    refute_received {:remote_review_index_delta, _, _}
    refute_received {:remote_review_index_snapshot, _, _}

    # Stale ack while idle triggers snapshot resync.
    assert :ok = RemoteAPI.ack_review_index(sub, epoch1, 0)
    assert_receive {:remote_review_index_snapshot, ^ref, {^epoch1, ^rev1, [^f1]}}
    assert :ok = RemoteAPI.ack_review_index(sub, epoch1, rev1)

    # Dirty threshold overflow (> 2) triggers full snapshot resync.
    f2 = Path.join(ctx.project, "b.ex")
    write_review(ctx.swap_dir, f2, true)
    announce_saved(ctx, f2)
    assert_receive {:remote_review_index_delta, ^ref, {^epoch1, rev2, [^f2], []}}

    hook = HandledObserver.observe(sub.pid)
    extra = for name <- ["c.ex", "d.ex", "e.ex"], do: Path.join(ctx.project, name)

    Enum.each(extra, fn path ->
      write_review(ctx.swap_dir, path, true)
      announce_saved(ctx, path)
    end)

    assert_receive {:handled, _, {:minga_event, :review_index_changed, %ChangedEvent{count: 5}},
                    _}

    HandledObserver.unobserve(sub.pid, hook)

    assert :ok = RemoteAPI.ack_review_index(sub, epoch1, rev2)
    assert_receive {:remote_review_index_snapshot, ^ref, {^epoch1, rev3, files}}
    assert files == Enum.sort([f1, f2 | extra])
    assert :ok = RemoteAPI.ack_review_index(sub, epoch1, rev3)

    # Restarting ReviewIndex yields a fresh epoch and triggers snapshot resync.
    mon = Process.monitor(index)
    :ok = DynamicSupervisor.terminate_child(ctx.supervisor, index)
    assert_receive {:DOWN, ^mon, :process, ^index, _}
    wait_until_unregistered(ctx.registry, Path.expand(ctx.project))

    {:ok, restarted} = ReviewIndex.ensure_started(ctx.project, ctx.opts)
    _ = Call.state(restarted)
    assert_receive {:remote_review_index_snapshot, ^ref, {epoch2, _rev, _initial}}
    assert epoch2 != epoch1

    # Also verify an idle restart with zero unreviewed files still pushes a fresh epoch.
    empty_project = Minga.Test.TempDir.create!()
    {:ok, empty_index} = ReviewIndex.ensure_started(empty_project, ctx.opts)
    _ = Call.state(empty_index)

    assert {:ok, %{ref: empty_ref} = empty_sub, {empty_epoch1, 1, []}} =
             RemoteAPI.subscribe_review_index(self(),
               root: empty_project,
               events_registry: ctx.events,
               review_index_opts: ctx.opts
             )

    on_exit(fn -> RemoteAPI.unsubscribe_review_index(empty_sub) end)

    empty_mon = Process.monitor(empty_index)
    :ok = DynamicSupervisor.terminate_child(ctx.supervisor, empty_index)
    assert_receive {:DOWN, ^empty_mon, :process, ^empty_index, _}
    wait_until_unregistered(ctx.registry, Path.expand(empty_project))

    {:ok, _empty_restarted} = ReviewIndex.ensure_started(empty_project, ctx.opts)
    assert_receive {:remote_review_index_snapshot, ^empty_ref, {empty_epoch2, 1, []}}
    assert empty_epoch2 != empty_epoch1

    # Subscriber crash cleans up event subscription.
    {client, client_ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, sub2, _snap} =
             RemoteAPI.subscribe_review_index(client,
               root: ctx.project,
               events_registry: ctx.events,
               review_index_opts: ctx.opts
             )

    relay_mon = Process.monitor(sub2.pid)
    send(client, :stop)
    assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    assert_receive {:DOWN, ^relay_mon, :process, _, :normal}
    RemoteAPI.unsubscribe_review_index(sub)
    Call.state(sub.pid)
  catch
    :exit, _ -> :ok
  end
end
