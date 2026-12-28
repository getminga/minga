defmodule MingaAgent.RemoteAPI.DiagnosticsSubscriberTest do
  use ExUnit.Case, async: true

  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Events
  alias Minga.Events.DiagnosticsUpdatedEvent
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI

  setup do
    id = System.unique_integer([:positive])
    events = :"diag_sub_events_#{id}"
    server = :"diag_sub_server_#{id}"
    start_supervised!({Events, name: events}, id: {:events, id})
    start_supervised!({Diagnostics, name: server, events_registry: events}, id: {:diag, id})
    %{events: events, server: server}
  end

  defp make_diag(message) do
    %Diagnostic{
      range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 5},
      severity: :error,
      message: message,
      source: "test_server",
      code: nil,
      advisory: false
    }
  end

  defp subscribe(ctx, extra_opts) do
    opts =
      [server: ctx.server, events_registry: ctx.events]
      |> Keyword.merge(extra_opts)

    RemoteAPI.subscribe_diagnostics(self(), opts)
  end

  test "returns nil when unavailable and pushes snapshot once server publishes" do
    id = System.unique_integer([:positive])
    events = :"diag_delayed_events_#{id}"
    server = :"diag_delayed_server_#{id}"
    start_supervised!({Events, name: events}, id: {:delayed_events, id})

    assert {:ok, %{ref: ref} = sub, nil} =
             RemoteAPI.subscribe_diagnostics(self(), server: server, events_registry: events)

    on_exit(fn -> RemoteAPI.unsubscribe_diagnostics(sub) end)

    start_supervised!({Diagnostics, name: server, events_registry: events},
      id: {:delayed_diag, id}
    )

    assert_receive {:remote_diagnostics_snapshot, ^ref, {epoch, 1, []}}
    assert epoch > 0
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch, 1)

    d = make_diag("boot")
    :ok = Diagnostics.publish(server, :checker, "file:///proj/a.ex", [d])

    assert_receive {:remote_diagnostics_delta, ^ref,
                    {^epoch, 2, [{"file:///proj/a.ex", [^d]}], []}}

    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch, 2)
  end

  test "streams deltas, filters uri_prefix, enforces credit gating, and coalesces rapid URI updates",
       ctx do
    u1 = "file:///proj/a.ex"
    u2 = "file:///proj/b.ex"
    other = "file:///other/x.ex"
    d1 = make_diag("d1")
    d2 = make_diag("d2")
    d3 = make_diag("d3")

    :ok = Diagnostics.publish(ctx.server, :checker, u1, [d1])
    :ok = Diagnostics.publish(ctx.server, :checker, other, [d1])

    assert {:ok, %{ref: ref} = sub, {epoch, rev1, [{^u1, [^d1]}]}} =
             subscribe(ctx, uri_prefix: "file:///proj")

    on_exit(fn -> RemoteAPI.unsubscribe_diagnostics(sub) end)

    # Unrelated URI prefix produces zero messages.
    :ok = Diagnostics.publish(ctx.server, :checker, other, [d2])
    Call.state(sub.pid)
    refute_received {:remote_diagnostics_delta, _, _}
    refute_received {:remote_diagnostics_snapshot, _, _}

    # First matching update consumes the single credit slot.
    :ok = Diagnostics.publish(ctx.server, :checker, u1, [d2])
    assert_receive {:remote_diagnostics_delta, ^ref, {^epoch, rev2, [{^u1, [^d2]}], []}}
    assert rev2 > rev1

    # While rev2 is unacked, update u1, add u2, and clear u1; both u1 and u2 coalesce cleanly.
    hook = HandledObserver.observe(sub.pid)
    :ok = Diagnostics.publish(ctx.server, :checker, u2, [d3])
    :ok = Diagnostics.clear(ctx.server, :checker, u1)

    assert_receive {:handled, _,
                    {:minga_event, :diagnostics_updated, %DiagnosticsUpdatedEvent{uri: ^u1}}, _}

    HandledObserver.unobserve(sub.pid, hook)

    refute_received {:remote_diagnostics_delta, _, _}

    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch, rev2)
    assert_receive {:remote_diagnostics_delta, ^ref, {^epoch, rev3, [{^u2, [^d3]}], [^u1]}}
    assert rev3 > rev2
  end

  test "resyncs on dirty threshold overflow, fresh epoch, stale ack while idle, and cleans up on crash" do
    id = System.unique_integer([:positive])
    events = :"diag_resync_events_#{id}"
    server = :"diag_resync_server_#{id}"
    start_supervised!({Events, name: events}, id: {:resync_events, id})

    child_spec = {Diagnostics, [name: server, events_registry: events]}

    sup =
      start_supervised!(%{
        id: :diag_sup,
        start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
      })

    u1 = "file:///proj/a.ex"
    d1 = make_diag("d1")
    :ok = Diagnostics.publish(server, :checker, u1, [d1])

    assert {:ok, %{ref: ref} = sub, {epoch1, rev1, [{^u1, [^d1]}]}} =
             RemoteAPI.subscribe_diagnostics(self(),
               server: server,
               events_registry: events,
               max_dirty_ids: 2
             )

    on_exit(fn -> RemoteAPI.unsubscribe_diagnostics(sub) end)

    # Stale ack while idle triggers snapshot resync.
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch1, 0)
    assert_receive {:remote_diagnostics_snapshot, ^ref, {^epoch1, ^rev1, [{^u1, [^d1]}]}}
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch1, rev1)

    # Dirty threshold overflow triggers snapshot resync.
    u2 = "file:///proj/b.ex"
    :ok = Diagnostics.publish(server, :checker, u2, [d1])
    assert_receive {:remote_diagnostics_delta, ^ref, {^epoch1, rev2, [{^u2, [^d1]}], []}}

    hook = HandledObserver.observe(sub.pid)

    for name <- ["c.ex", "d.ex", "e.ex"] do
      :ok = Diagnostics.publish(server, :checker, "file:///proj/#{name}", [d1])
    end

    assert_receive {:handled, _,
                    {:minga_event, :diagnostics_updated,
                     %DiagnosticsUpdatedEvent{uri: "file:///proj/e.ex"}}, _}

    HandledObserver.unobserve(sub.pid, hook)

    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch1, rev2)
    assert_receive {:remote_diagnostics_snapshot, ^ref, {^epoch1, rev3, entries}}

    assert Enum.map(entries, &elem(&1, 0)) == [
             "file:///proj/a.ex",
             "file:///proj/b.ex",
             "file:///proj/c.ex",
             "file:///proj/d.ex",
             "file:///proj/e.ex"
           ]

    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch1, rev3)

    # Restart yields fresh epoch and triggers snapshot resync immediately with no follow-up mutation.
    assert :ok = Supervisor.terminate_child(sup, Diagnostics)
    assert {:ok, _pid} = Supervisor.restart_child(sup, Diagnostics)

    assert_receive {:remote_diagnostics_snapshot, ^ref, {epoch2, 1, []}}
    assert epoch2 != epoch1
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch2, 1)

    # Unsubscribe and crash cleanup leave zero subscriptions in Events registry.
    RemoteAPI.unsubscribe_diagnostics(sub)
    mon1 = Process.monitor(sub.pid)
    assert_receive {:DOWN, ^mon1, :process, _, :normal}
    assert Registry.lookup(events, :diagnostics_updated) == []

    {client, client_ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, sub2, _snap} =
             RemoteAPI.subscribe_diagnostics(client, server: server, events_registry: events)

    mon2 = Process.monitor(sub2.pid)
    send(client, :stop)
    assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    assert_receive {:DOWN, ^mon2, :process, _, :normal}
    assert Registry.lookup(events, :diagnostics_updated) == []
  end

  test "returns :unavailable without crashing when Diagnostics stops mid-stream", ctx do
    alias MingaAgent.RemoteAPI.DiagnosticsSubscriber

    u1 = "file:///proj/a.ex"
    d1 = make_diag("d1")
    :ok = Diagnostics.publish(ctx.server, :checker, u1, [d1])

    missing_server = :"diag_missing_#{System.unique_integer([:positive])}"
    adapter_state = %{server: missing_server, uri_prefix: nil, events_registry: ctx.events}
    baseline = %{epoch: 1, rev: 1, data: %{u1 => [d1]}}

    assert :unavailable =
             DiagnosticsSubscriber.diff_or_delta(baseline, MapSet.new([u1]), adapter_state)

    assert nil == DiagnosticsSubscriber.snapshot(adapter_state, :manual)

    # Dirty snapshot distinguishes present vs cleared URIs atomically with version.
    assert {{epoch, rev}, [{^u1, [^d1]}, {"file:///proj/none.ex", :deleted}]} =
             Diagnostics.dirty_snapshot(ctx.server, [u1, "file:///proj/none.ex"])

    assert {^epoch, ^rev} = Diagnostics.version(ctx.server)

    # Also verify a live relay survives a server disappearance on event wakeup.
    temp_server = :"diag_stop_#{System.unique_integer([:positive])}"
    {:ok, temp_pid} = Diagnostics.start_link(name: temp_server, events_registry: ctx.events)
    :ok = Diagnostics.publish(temp_server, :checker, u1, [d1])
    {temp_epoch, temp_rev} = Diagnostics.version(temp_server)

    assert {:ok, %{ref: ref} = sub, {^temp_epoch, ^temp_rev, [{^u1, [^d1]}]}} =
             RemoteAPI.subscribe_diagnostics(self(),
               server: temp_server,
               events_registry: ctx.events
             )

    on_exit(fn -> RemoteAPI.unsubscribe_diagnostics(sub) end)

    mon = Process.monitor(temp_pid)
    :ok = GenServer.stop(temp_pid)
    assert_receive {:DOWN, ^mon, :process, ^temp_pid, :normal}

    Events.broadcast(
      :diagnostics_updated,
      %DiagnosticsUpdatedEvent{uri: u1, source: :checker},
      ctx.events
    )

    Call.state(sub.pid)
    assert Process.alive?(sub.pid)
    refute_received {:remote_diagnostics_delta, ^ref, _}

    start_supervised!({Diagnostics, name: temp_server, events_registry: ctx.events},
      id: {:diag_restarted, System.unique_integer([:positive])}
    )

    assert_receive {:remote_diagnostics_snapshot, ^ref, {epoch2, 1, []}}
    assert epoch2 != epoch
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch2, 1)

    :ok = Diagnostics.publish(temp_server, :checker, u1, [d1])
    assert_receive {:remote_diagnostics_delta, ^ref, {^epoch2, 2, [{^u1, [^d1]}], []}}
  end

  test "clear_source across multiple URIs never emits two distinct deltas with the same revision",
       ctx do
    u1 = "file:///proj/a.ex"
    u2 = "file:///proj/b.ex"
    d1 = make_diag("d1")
    d2 = make_diag("d2")

    :ok = Diagnostics.publish(ctx.server, :checker, u1, [d1])
    :ok = Diagnostics.publish(ctx.server, :checker, u2, [d2])

    assert {:ok, %{ref: ref} = sub, {epoch, rev1, [{^u1, [^d1]}, {^u2, [^d2]}]}} =
             RemoteAPI.subscribe_diagnostics(self(),
               server: ctx.server,
               events_registry: ctx.events
             )

    on_exit(fn -> RemoteAPI.unsubscribe_diagnostics(sub) end)

    :ok = Diagnostics.clear_source(ctx.server, :checker)

    # First frame accounts for all changes through its revision (either full snapshot or coalesced delta).
    rev2 =
      receive do
        {:remote_diagnostics_snapshot, ^ref, {^epoch, rev, []}} ->
          rev

        {:remote_diagnostics_delta, ^ref, {^epoch, rev, [], [^u1, ^u2]}} ->
          rev
      after
        2_000 -> flunk("expected clear_source snapshot or coalesced delta")
      end

    assert rev2 > rev1
    assert :ok = RemoteAPI.ack_diagnostics(sub, epoch, rev2)

    # Drain relay mailbox; no second delta may arrive at the same revision.
    Call.state(sub.pid)
    refute_received {:remote_diagnostics_delta, ^ref, {^epoch, ^rev2, _, _}}
    refute_received {:remote_diagnostics_snapshot, ^ref, {^epoch, ^rev2, _}}
  end
end
