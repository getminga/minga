defmodule Minga.Distribution.ConnectionManagerTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Config
  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.Events.NodeConnectedEvent
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Events

  test "connected_nodes/0 is safe when manager is not running" do
    assert is_list(ConnectionManager.connected_nodes())
  end

  test "starts with no configured servers" do
    {:ok, pid} =
      start_supervised({ConnectionManager, name: nil, servers: [], connect_on_init: false})

    assert GenServer.call(pid, :connected_nodes) == []
  end

  test "query API reports disconnected configured servers" do
    servers = [%{name: "home", node: :"minga_server@home.test", cookie: :secret}]

    {:ok, pid} =
      start_supervised({ConnectionManager, name: nil, servers: servers, connect_on_init: false})

    assert GenServer.call(pid, :connected_nodes) == [
             {"home", :"minga_server@home.test", :disconnected}
           ]

    assert GenServer.call(pid, {:node_for_server, "home"}) == {:error, :disconnected}

    assert GenServer.call(pid, {:server_name_for_node, :"minga_server@home.test"}) ==
             {:ok, "home"}

    assert GenServer.call(pid, {:connected?, "home"}) == false
  end

  test "backoff is capped at thirty seconds" do
    assert ConnectionManager.backoff_ms(0) == 1_000
    assert ConnectionManager.backoff_ms(1) == 2_000
    assert ConnectionManager.backoff_ms(5) == 30_000
    assert ConnectionManager.backoff_ms(12) == 30_000
  end

  test "connect_all broadcasts node_connected" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)

    node = :"remote@127.0.0.1"
    servers = [%{name: "local", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} = start_connection_manager(servers, registry)

    send(pid, :connect_all)

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "local", node: connected_node}},
                   1_000

    assert connected_node == node
  end

  test "nodedown broadcasts node_disconnected and does not create duplicate retry timers" do
    registry = start_events_registry()
    Events.subscribe(:node_connected, registry)
    Events.subscribe(:node_disconnected, registry)

    node = :"remote@127.0.0.1"
    servers = [%{name: "local", node: node, cookie: :abcdefghijklmnopqrstuvwxyz123456}]

    {:ok, pid} = start_connection_manager(servers, registry)

    send(pid, :connect_all)
    assert_receive {:minga_event, :node_connected, %NodeConnectedEvent{}}, 1_000

    send(pid, {:nodedown, node, :test_down})
    :sys.get_state(pid)

    assert_receive {:minga_event, :node_disconnected,
                    %NodeDisconnectedEvent{
                      server_name: "local",
                      node: disconnected_node,
                      reason: :test_down,
                      disconnected_at: %DateTime{}
                    }}

    assert disconnected_node == node
    first_timer = retry_timer(pid, "local")
    assert is_reference(first_timer)

    send(pid, {:nodedown, node, :duplicate_down})
    :sys.get_state(pid)

    assert retry_timer(pid, "local") == first_timer
    refute_receive {:minga_event, :node_disconnected, %NodeDisconnectedEvent{}}, 50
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
         connect_on_init: false,
         connect_fun: fn _node ->
           send(test_pid, {:connect_started, self()})

           receive do
             :finish_connect -> false
           after
             5_000 -> false
           end
         end,
         monitor_fun: fn _node, _flag -> true end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    send(pid, :connect_all)
    assert_receive {:connect_started, connect_pid}, 1_000
    assert GenServer.call(pid, :connected_nodes) == [{"slow", node, :disconnected}]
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
         connect_on_init: false,
         connect_fun: fn _node -> true end,
         disconnect_fun: fn n ->
           send(test_pid, {:disconnected_incompatible, n})
           true
         end,
         version_check_fun: fn _node -> {:upgrade_required, {:version_mismatch, 0, 1}} end,
         monitor_fun: fn _node, _flag -> true end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    send(pid, :connect_all)

    assert_receive {:disconnected_incompatible, ^node}, 1_000
    :sys.get_state(pid)

    assert GenServer.call(pid, :connected_nodes) == [{"legacy", node, :upgrade_required}]
    assert GenServer.call(pid, {:node_for_server, "legacy"}) == {:error, :upgrade_required}
    assert GenServer.call(pid, {:connected?, "legacy"}) == false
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
         connect_on_init: false,
         connect_fun: fn _node -> true end,
         disconnect_fun: fn n ->
           send(test_pid, {:disconnected_error, n})
           true
         end,
         version_check_fun: fn _node -> {:error, :rpc_timeout} end,
         monitor_fun: fn _node, _flag -> true end,
         set_cookie_fun: fn _node, _cookie -> true end}
      )

    send(pid, :connect_all)

    assert_receive {:disconnected_error, ^node}, 1_000
    :sys.get_state(pid)

    assert GenServer.call(pid, :connected_nodes) == [{"broken", node, :disconnected}]
    assert GenServer.call(pid, {:node_for_server, "broken"}) == {:error, :disconnected}
    assert GenServer.call(pid, {:connected?, "broken"}) == false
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
       connect_on_init: false,
       connect_fun: fn _node -> true end,
       capabilities_fun: fn
         ^linux_node -> {:ok, linux_caps}
         # Older node lacking worker_capabilities/0 gracefully resolves to nil.
         ^mac_node -> {:ok, nil}
       end,
       monitor_fun: fn _node, _flag -> true end,
       set_cookie_fun: fn _node, _cookie -> true end})

    send(pid, :connect_all)

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "basement", capabilities: ^linux_caps}},
                   1_000

    assert_receive {:minga_event, :node_connected,
                    %NodeConnectedEvent{server_name: "studio", capabilities: nil}},
                   1_000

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
    send(pid, {:nodedown, linux_node})
    assert_receive {:minga_event, :node_disconnected, %{server_name: "basement"}}, 1_000
    assert {:error, :disconnected} = ConnectionManager.worker_capabilities(pid, "basement")
  end

  @spec start_connection_manager([Config.server_entry()], Minga.Events.registry()) :: {:ok, pid()}
  defp start_connection_manager(servers, registry) do
    start_supervised(
      {ConnectionManager,
       name: nil,
       servers: servers,
       events_registry: registry,
       connect_on_init: false,
       connect_fun: fn _node -> true end,
       monitor_fun: fn _node, _flag -> true end,
       set_cookie_fun: fn _node, _cookie -> true end}
    )
  end

  @spec start_events_registry() :: atom()
  defp start_events_registry do
    name = :"connection_manager_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  defp retry_timer(pid, server_name) do
    ConnectionManager.retry_timer(pid, server_name)
  end
end
