defmodule Minga.Distribution.ConnectionManagerTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config
  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.Events.NodeConnectedEvent
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Events
  alias Minga.Test.Call

  test "connected_nodes/0 is safe when manager is not running" do
    assert is_list(ConnectionManager.connected_nodes())
  end

  test "starts with no configured servers" do
    {:ok, pid} =
      start_supervised({ConnectionManager, name: nil, servers: []})

    assert Call.call(pid, :connected_nodes) == []
  end

  test "query API reports disconnected configured servers" do
    servers = [%{name: "home", node: :"minga_server@home.test", cookie: :secret}]

    {:ok, pid} =
      start_supervised({ConnectionManager, name: nil, servers: servers})

    assert Call.call(pid, :connected_nodes) == [
             {"home", :"minga_server@home.test", :disconnected}
           ]

    assert Call.call(pid, {:node_for_server, "home"}) == {:error, :disconnected}

    assert Call.call(pid, {:server_name_for_node, :"minga_server@home.test"}) ==
             {:ok, "home"}

    assert Call.call(pid, {:connected?, "home"}) == false
  end

  test "backoff is capped at thirty seconds" do
    assert ConnectionManager.backoff_ms(0) == 1_000
    assert ConnectionManager.backoff_ms(1) == 2_000
    assert ConnectionManager.backoff_ms(5) == 30_000
    assert ConnectionManager.backoff_ms(12) == 30_000
  end

  test "connecting a selected destination broadcasts node_connected" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)

    node = :"remote@127.0.0.1"
    servers = [%{name: "local", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} = start_connection_manager(servers, registry)

    connect(pid)

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "local", node: connected_node}}

    assert connected_node == node
  end

  test "nodedown broadcasts node_disconnected and does not create duplicate retry timers" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)
    Events.subscribe(:node_disconnected, registry)

    node = :"remote@127.0.0.1"
    servers = [%{name: "local", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} = start_connection_manager(servers, registry)

    connect(pid)
    assert_receive {:minga_event, :node_connected, %NodeConnectedEvent{}}

    lose(pid, node)
    Call.state(pid)

    assert_receive {:minga_event, :node_disconnected,
                    %NodeDisconnectedEvent{
                      server_name: "local",
                      node: disconnected_node,
                      reason: :nodedown,
                      retry_revision: revision,
                      disconnected_at: %DateTime{}
                    }}

    assert disconnected_node == node
    first_timer = retry_timer(pid, "local")
    assert is_reference(first_timer)

    send(pid, {:peer_result, "local", make_ref(), :nodedown})
    Call.state(pid)

    assert retry_timer(pid, "local") == first_timer
    refute_receive {:minga_event, :node_disconnected, %NodeDisconnectedEvent{}}, 50

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{resumed: %{revision: ^revision, node: ^node} = online}}

    assert ConnectionManager.current?(online)
  end

  for phase <- [:scheduled, :reconnected] do
    test "Disconnect from the last live row still wins when retry is #{phase}" do
      entry = %{name: "desk", node: :"desk@127.0.0.1", cookie: :abcdefghijklmnopqrstuvwxyz123456}
      {:ok, manager} = start_connection_manager([entry], start_events_registry())
      connect(manager)
      assert_receive {:remote_hosts, :dial, {:connected, displayed}}

      send(manager, {:peer_result, displayed.name, displayed.attempt, :nodedown})
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry]}}

      if unquote(phase) == :reconnected do
        send(manager, {:retry, retry.name, retry.attempt})

        assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connected, attempt: attempt}]}}
                       when attempt != displayed.attempt
      end

      ConnectionManager.disconnect(displayed, manager)
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = offline]}}
      send(manager, {:retry, retry.name, retry.attempt})
      assert Call.call(manager, :connected_nodes) == [{"desk", entry.node, :disconnected}]
      assert is_nil(retry_timer(manager, entry.name))

      ConnectionManager.connect(offline, :new_demand, manager)
      assert_receive {:remote_hosts, :new_demand, {:connected, fresh}}
      ConnectionManager.disconnect(displayed, manager)
      assert ConnectionManager.current?(fresh)
    end
  end

  test "a confirmed connection keeps its grant across failed retries and resets backoff on success" do
    caller = self()

    entry = %{
      name: "desk",
      node: :"outage@activation.test",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)

    dial = fn _ ->
      send(caller, {:dialing, self()})

      receive do
        {:finish, result} -> result
      end
    end

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         events_registry: registry,
         set_cookie_fun: fn _, _ -> true end,
         connect_fun: dial,
         disconnect_fun: fn _ -> send(caller, :closed) end}
      )

    connect(manager)
    assert_receive {:dialing, first}
    send(first, {:finish, true})
    assert_receive {:remote_hosts, :dial, {:connected, %{revision: revision} = live}}
    send(manager, {:peer_result, live.name, live.attempt, :nodedown})
    assert_receive :closed

    for result <- [false, false, true] do
      assert_receive {:remote_hosts, :changed,
                      {:ok, [%{status: :reconnecting, revision: ^revision} = retry]}}

      send(manager, {:retry, retry.name, retry.attempt})
      assert_receive {:dialing, next}
      send(next, {:finish, result})
    end

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{resumed: %{revision: ^revision} = resumed}}

    assert ConnectionManager.current?(resumed)
    send(manager, {:peer_result, resumed.name, resumed.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry]}}
    assert Process.read_timer(retry_timer(manager, "desk")) <= ConnectionManager.backoff_ms(0)
    ConnectionManager.disconnect(live, manager)
    send(manager, {:retry, retry.name, retry.attempt})
    assert is_nil(retry_timer(manager, "desk"))
    refute_received {:dialing, _}
  end

  test "Cancel from Reconnecting crosses the retry timer but not a fresh Connect" do
    caller = self()

    entry = %{
      name: "desk",
      node: :"timer@activation.test",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    dial = fn _ ->
      send(caller, {:dialing, self()})

      receive do
        :finish -> true
      end
    end

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         events_registry: start_events_registry(),
         set_cookie_fun: fn _, _ -> true end,
         connect_fun: dial,
         disconnect_fun: fn _ -> send(caller, {:closed, self()}) end}
      )

    connect(manager)
    assert_receive {:dialing, first}
    send(first, :finish)
    assert_receive {:remote_hosts, :dial, {:connected, live}}
    send(manager, {:peer_result, live.name, live.attempt, :nodedown})
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry]}}
    assert_receive {:closed, ^first}

    send(manager, {:retry, retry.name, retry.attempt})
    assert_receive {:dialing, pending}
    ConnectionManager.disconnect(retry, manager)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = offline]}}
    send(pending, :finish)
    assert_receive {:closed, ^pending}

    ConnectionManager.connect(offline, :again, manager)
    assert_receive {:dialing, fresh}
    ConnectionManager.disconnect(retry, manager)
    send(fresh, :finish)
    assert_receive {:remote_hosts, :again, {:connected, online}}
    assert ConnectionManager.current?(online)
  end

  test "status reads do not wait for an in-flight connect attempt" do
    test_pid = self()
    node = :"slow@127.0.0.1"
    servers = [%{name: "slow", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} =
      start_supervised(
        {ConnectionManager,
         name: nil,
         servers: servers,
         connect_fun: fn _node ->
           send(test_pid, {:connect_started, self()})

           receive do
             :finish_connect -> false
           after
             wait_timeout() -> false
           end
         end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    connect(pid)
    assert_receive {:connect_started, connect_pid}
    assert Call.call(pid, :connected_nodes) == [{"slow", node, :disconnected}]
    send(connect_pid, :finish_connect)
  end

  test "remote_api_version mismatch disconnects and surfaces :upgrade_required" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)
    test_pid = self()

    node = :"old_remote@127.0.0.1"
    servers = [%{name: "legacy", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} =
      start_supervised(
        {ConnectionManager,
         name: nil,
         servers: servers,
         events_registry: registry,
         connect_fun: fn _node -> true end,
         disconnect_fun: fn n ->
           send(test_pid, {:disconnected_incompatible, n})
           true
         end,
         version_check_fun: fn _node -> {:upgrade_required, {:version_mismatch, 0, 1}} end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    connect(pid)

    assert_receive {:remote_hosts, :dial, {:error, :upgrade_required}}
    assert_receive {:disconnected_incompatible, ^node}
    Call.state(pid)

    assert Call.call(pid, :connected_nodes) == [{"legacy", node, :upgrade_required}]
    assert Call.call(pid, {:node_for_server, "legacy"}) == {:error, :upgrade_required}
    assert Call.call(pid, {:connected?, "legacy"}) == false
    refute_receive {:minga_event, :node_connected, %NodeConnectedEvent{}}, 50
  end

  test "version_check error disconnects node and keeps server disconnected" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)
    test_pid = self()

    node = :"broken_remote@127.0.0.1"
    servers = [%{name: "broken", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} =
      start_supervised(
        {ConnectionManager,
         name: nil,
         servers: servers,
         events_registry: registry,
         connect_fun: fn _node -> true end,
         disconnect_fun: fn n ->
           send(test_pid, {:disconnected_error, n})
           true
         end,
         version_check_fun: fn _node -> {:error, :rpc_timeout} end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    connect(pid)

    assert_receive {:disconnected_error, ^node}
    Call.state(pid)

    assert Call.call(pid, :connected_nodes) == [{"broken", node, :disconnected}]
    assert Call.call(pid, {:node_for_server, "broken"}) == {:error, :disconnected}
    assert Call.call(pid, {:connected?, "broken"}) == false
    refute_receive {:minga_event, :node_connected, %NodeConnectedEvent{}}, 50
  end

  test "check_remote_api_version returns :ok for local node" do
    assert :ok = ConnectionManager.check_remote_api_version(Node.self())
  end

  test "caches worker capabilities on connect, withdraws on nodedown/draining, and filters available_workers" do
    registry = start_events_registry()
    Minga.Events.subscribe(:node_connected, registry)
    Minga.Events.subscribe(:node_disconnected, registry)

    linux_node = :worker@basement
    mac_node = :worker@studio

    linux_caps = %{
      node: linux_node,
      os: :linux,
      arch: "x86_64",
      schedulers_online: 16,
      toolchains: [:elixir, :go, :zig, :git],
      repo_roots: ["/srv/code"],
      repos: [
        %{path: "/srv/code/minga", basename: "minga", remote_url: "github.com/jsmestad/minga"}
      ],
      draining?: false
    }

    servers = [
      %{name: "basement", node: linux_node, cookie: :secret},
      %{name: "studio", node: mac_node, cookie: :secret}
    ]

    {:ok, pid} =
      start_supervised({ConnectionManager,
       name: nil,
       servers: servers,
       events_registry: registry,
       connect_fun: fn _node -> true end,
       capabilities_fun: fn
         ^linux_node -> {:ok, linux_caps}
         # Older node lacking worker_capabilities/0 gracefully resolves to nil.
         ^mac_node -> {:ok, nil}
       end,
       set_cookie_fun: fn _node, _cookie -> true end})

    connect(pid)

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "basement", capabilities: ^linux_caps}}

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "studio", capabilities: nil}}

    assert {:ok, ^linux_caps} = ConnectionManager.worker_capabilities(pid, "basement")
    assert {:ok, nil} = ConnectionManager.worker_capabilities(pid, "studio")

    local_repo = %{
      path: "/Users/justin/code/self/minga",
      basename: "minga",
      remote_url: "github.com/jsmestad/minga"
    }

    assert [%{server_name: "basement", matched_repo_path: "/srv/code/minga"}] =
             ConnectionManager.available_workers(pid, platform: :linux, repo: local_repo)

    assert [] = ConnectionManager.available_workers(pid, platform: :macos, repo: local_repo)

    # Draining immediately removes the worker from available_workers.
    ConnectionManager.mark_draining(pid, linux_node)
    assert [] = ConnectionManager.available_workers(pid, platform: :linux, repo: local_repo)

    # Node down withdraws cached capabilities and disconnects cleanly.
    lose(pid, linux_node)
    assert_receive {:minga_event, :node_disconnected, %{server_name: "basement"}}
    assert {:error, :disconnected} = ConnectionManager.worker_capabilities(pid, "basement")
  end

  test "one pending startup serves both hosts and a joined dial cannot outlive cancellation" do
    caller = self()

    entries =
      for n <- [:"first@activation.test", :"second@activation.test"],
          do: %{node: n, name: Atom.to_string(n), cookie: :abcdefghijklmnopqrstuvwxyz123456}

    pid =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: entries,
         start_fun: fn ->
           send(caller, {:starting, self()})

           receive do
             :resume -> :ok
           end
         end,
         connect_fun: fn peer ->
           send(caller, {:dial, peer})
           true
         end,
         set_cookie_fun: fn _, _ -> true end}
      )

    # Hold startup until both peer workers have reached the manager. A
    # :connecting row alone only says that the worker has been spawned.
    :ok =
      :sys.install(
        pid,
        {fn
           test, {:in, {:"$gen_call", _, {:start, name, _}}}, _ ->
             send(test, {:waiting_for_startup, name})
             test

           test, _, _ ->
             test
         end, caller}
      )

    ConnectionManager.lookup(:inventory, pid)
    assert_receive {:remote_hosts, :inventory, {:ok, [first, second]}}
    ConnectionManager.connect(first, :first, pid)
    ConnectionManager.connect(first, :joined, pid)
    ConnectionManager.connect(second, :second, pid)
    assert_receive {:starting, starter}
    assert_receive {:waiting_for_startup, "first@activation.test"}
    assert_receive {:waiting_for_startup, "second@activation.test"}

    assert_receive {:remote_hosts, :changed,
                    {:ok, [%{status: :connecting} = pending, %{status: :connecting}]}}

    ConnectionManager.disconnect(pending, pid)
    assert_receive {:remote_hosts, :first, {:error, :disconnected}}
    assert_receive {:remote_hosts, :joined, {:error, :disconnected}}
    send(starter, :resume)
    assert_receive {:remote_hosts, :second, {:connected, live}}
    assert live.node == second.node
    assert_receive {:dial, :"second@activation.test"}
    refute_received {:dial, :"first@activation.test"}
    refute_received {:starting, _}
    send(pid, {:peer_result, first.name, pending.attempt, {:connected, nil}})
    assert ConnectionManager.current?(live)
    refute ConnectionManager.current?(pending)
  end

  test "an endpoint edit while dialing retires its socket before a stale success can replace the new peer" do
    caller = self()

    original = %{
      name: "build",
      node: :"build@old.example",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    replacement = %{original | node: :"build@new.example"}
    source = start_supervised!({Agent, fn -> original end})

    pid =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         load_fun: fn -> {:ok, [Agent.get(source, & &1)]} end,
         set_cookie_fun: fn _, _ -> true end,
         connect_fun: fn peer ->
           if peer == original.node do
             send(caller, {:held, self()})

             receive do
               :resume -> :ok
             end
           end

           true
         end,
         disconnect_fun: fn node -> send(caller, {:closed, node}) end}
      )

    ConnectionManager.lookup(:one, pid)
    assert_receive {:remote_hosts, :one, {:ok, [row]}}
    ConnectionManager.connect(row, :old, pid)
    assert_receive {:held, waiter}
    Agent.update(source, fn _ -> replacement end)
    ConnectionManager.lookup(:two, pid)
    assert_receive {:remote_hosts, :old, {:error, :destination_changed}}
    assert_receive {:remote_hosts, :two, {:ok, [next]}}
    ConnectionManager.connect(next, :new, pid)
    assert_receive {:remote_hosts, :new, {:connected, online}}
    send(waiter, :resume)
    assert_receive {:closed, :"build@old.example"}
    ConnectionManager.disconnect(row, pid)
    assert ConnectionManager.current?(online)
    assert online.node == replacement.node
    refute_received {:closed, :"build@new.example"}
  end

  test "an owner restart refuses the old offer and closes a late peer before a fresh dial" do
    caller = self()

    server = %{
      node: :"restart@activation.test",
      name: "restart",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    opts = [
      name: nil,
      servers: [server],
      set_cookie_fun: fn _, _ -> true end,
      disconnect_fun: fn peer -> send(caller, {:closed, peer}) end
    ]

    held = fn _ ->
      send(caller, {:held, self()})

      receive do
        :resume -> true
      end
    end

    owner = start_supervised!({ConnectionManager, Keyword.put(opts, :connect_fun, held)})
    ConnectionManager.lookup(:first, owner)
    assert_receive {:remote_hosts, :first, {:ok, [original]}}
    ConnectionManager.connect(original, :old, owner)
    assert_receive {:held, worker}
    :ok = stop_supervised(ConnectionManager)

    restart =
      start_supervised!(
        {ConnectionManager,
         Keyword.put(opts, :connect_fun, fn peer ->
           send(caller, {:dial, peer})
           true
         end)}
      )

    ConnectionManager.connect(original, :stale, restart)
    assert_receive {:remote_hosts, :stale, {:error, :destination_changed}}
    send(worker, :resume)
    assert_receive {:closed, :"restart@activation.test"}
    refute_received {:dial, _}
    connect(restart)
    assert_receive {:remote_hosts, :dial, {:connected, live}}
    ConnectionManager.disconnect(original, restart)
    assert ConnectionManager.current?(live)
    refute_received {:closed, _}
  end

  test "a timed-out dial cannot publish a late handshake or disconnect its replacement" do
    caller = self()

    server = %{
      node: :"timeout@activation.test",
      name: "timeout",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    owner =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [server],
         set_cookie_fun: fn _, _ -> true end,
         connect_fun: fn _ ->
           send(caller, {:held, self()})

           receive do
             :resume -> true
           end
         end,
         disconnect_fun: fn peer -> send(caller, {:closed, peer}) end}
      )

    connect(owner)
    assert_receive {:held, worker}
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connecting} = pending]}}
    # Deliver the same deadline message as the production timer without
    # making the test race a wall-clock timeout.
    send(owner, {:peer_result, pending.name, pending.attempt, {:error, :timeout}})
    assert_receive {:remote_hosts, :dial, {:error, :timeout}}

    assert_receive {:remote_hosts, :changed,
                    {:ok, [%{status: :failed, error: :timeout} = failed]}}

    send(worker, :resume)
    assert_receive {:closed, :"timeout@activation.test"}
    ConnectionManager.connect(failed, :retry, owner)
    assert_receive {:held, retried}
    send(retried, :resume)
    assert_receive {:remote_hosts, :retry, {:connected, online}}
    ConnectionManager.disconnect(pending, owner)
    assert ConnectionManager.current?(online)
    refute_received {:closed, _}
  end

  @tag :tmp_dir
  test "a dead or revoked grant cannot authorize a pane or block the next registry write", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "servers.exs")

    entry = %{
      name: "studio",
      node: :"studio@127.0.0.1",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    assert :ok = Config.upsert(path, entry)

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         config_path: path,
         events_registry: start_events_registry(),
         connect_fun: fn _ -> true end,
         set_cookie_fun: fn _, _ -> true end}
      )

    ConnectionManager.lookup(:inventory, manager)
    assert_receive {:remote_hosts, :inventory, {:ok, [offline]}}
    pane = {:session, %{offer: 113}}
    ConnectionManager.connect(offline, pane, manager)
    assert_receive {:remote_hosts, ^pane, {:connected, online}}

    assert {:ok, revoked} = ConnectionManager.reserve(online, {self(), 113}, self())
    Minga.Distribution.AttachmentGrant.release(revoked)
    refute ConnectionManager.accept(online, 113, revoked)

    assert {:ok, {holder, _} = grant} = ConnectionManager.reserve(online, {self(), 113}, self())
    monitor = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^holder, :killed}
    assert :ok = Config.upsert(path, %{entry | node: :"moved@127.0.0.1"})
    refute ConnectionManager.accept(online, 113, grant)

    assert {:error, :destination_changed} =
             ConnectionManager.reserve(online, {self(), 113}, self())

    assert {:error, :not_authorized} = ConnectionManager.grant(entry, manager)
  end

  test "the last canceled pane retires an unaccepted handshake, but not an accepted lease" do
    entry = %{
      name: "studio",
      node: :"pending@activation.test",
      cookie: :abcdefghijklmnopqrstuvwxyz123456
    }

    {:ok, manager} = start_connection_manager([entry], start_events_registry())
    ConnectionManager.lookup(:inventory, manager)
    assert_receive {:remote_hosts, :inventory, {:ok, [offline]}}
    pane = {:session, %{offer: 101}}
    ConnectionManager.connect(offline, pane, manager)
    assert_receive {:remote_hosts, ^pane, {:connected, provisional}}
    assert {:error, :not_authorized} = ConnectionManager.grant(entry, manager)
    assert {:ok, canceled} = ConnectionManager.reserve(provisional, {self(), 101}, self())
    ConnectionManager.cancel(pane, manager)
    refute ConnectionManager.current?(provisional)
    refute ConnectionManager.accept(provisional, 101, canceled)
    assert_receive {:remote_hosts, :changed, {:ok, [%{status: :disconnected} = fresh]}}
    second = {:session, %{offer: 102}}
    third = {:session, %{offer: 103}}
    ConnectionManager.connect(fresh, second, manager)
    assert_receive {:remote_hosts, ^second, {:connected, online}}
    ConnectionManager.connect(online, third, manager)
    assert_receive {:remote_hosts, ^third, {:connected, ^online}}
    assert {:ok, grant} = ConnectionManager.reserve(online, {self(), 102}, self())
    refute ConnectionManager.accept(online, 103, grant)
    assert ConnectionManager.accept(online, 102, grant)
    refute ConnectionManager.accept(online, 102, grant)
    ConnectionManager.cancel(third, manager)
    assert ConnectionManager.current?(online)
    assert {:ok, ^online} = ConnectionManager.grant(entry, manager)
    rotated = %{entry | cookie: :zyxwvutsrqponmlkjihgfedcba654321}
    assert {:error, :not_authorized} = ConnectionManager.grant(rotated, manager)
    ConnectionManager.disconnect(online, manager)
    assert {:error, :not_authorized} = ConnectionManager.grant(entry, manager)
  end

  for phase <- [:dialing, :connected] do
    test "a lease killed when #{phase} cannot leave a socket behind" do
      caller = self()

      entry = %{
        name: "studio",
        node: :"orphan@activation.test",
        cookie: :abcdefghijklmnopqrstuvwxyz123456
      }

      manager =
        start_supervised!(
          {ConnectionManager,
           name: nil,
           servers: [entry],
           set_cookie_fun: fn _, _ -> true end,
           connect_fun: fn _ ->
             send(caller, {:dialing, self()})

             receive do
               :complete -> true
             end
           end,
           disconnect_fun: fn peer ->
             send(caller, {:closed, peer})
             true
           end}
        )

      connect(manager)
      assert_receive {:dialing, dialer}
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connecting} = initial]}}
      lease = Call.state(manager).servers["studio"].lease

      if unquote(phase) == :connected do
        send(dialer, :complete)
        assert_receive {:remote_hosts, :dial, {:connected, _}}
      end

      Process.exit(lease, :kill)
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :failed} = retry]}}
      if unquote(phase) == :dialing, do: send(dialer, :complete)
      assert_receive {:closed, :"orphan@activation.test"}
      ConnectionManager.connect(retry, :retry, manager)
      assert_receive {:dialing, replacement}
      send(replacement, :complete)
      assert_receive {:remote_hosts, :retry, {:connected, live}}
      ConnectionManager.disconnect(initial, manager)
      assert ConnectionManager.current?(live)
      refute_received {:closed, _}
    end
  end

  @spec start_connection_manager([Config.server_entry()], Minga.Events.registry()) :: {:ok, pid()}
  defp start_connection_manager(servers, registry) do
    start_supervised(
      {ConnectionManager,
       name: nil,
       servers: servers,
       events_registry: registry,
       connect_fun: fn _node -> true end,
       set_cookie_fun: fn _node, _cookie -> true end}
    )
  end

  @spec start_events_registry() :: atom()
  defp start_events_registry do
    name = :"connection_manager_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  defp connect(pid) do
    ConnectionManager.lookup(:list, pid)
    assert_receive {:remote_hosts, :list, {:ok, rows}}
    Enum.each(rows, &ConnectionManager.connect(&1, :dial, pid))
  end

  defp lose(pid, node) do
    assert_receive {:remote_hosts, :dial, {:connected, %{node: ^node} = row}}
    send(pid, {:peer_result, row.name, row.attempt, :nodedown})
  end

  defp retry_timer(pid, server_name) do
    ConnectionManager.retry_timer(pid, server_name)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
