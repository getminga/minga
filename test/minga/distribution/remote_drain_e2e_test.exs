defmodule Minga.Distribution.RemoteDrainE2ETest do
  # Boots a real distributed peer node and monitors global node down events.
  use Minga.Test.DistributedCase, async: false

  alias Minga.Distribution.ConnectionManager
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager

  @moduletag :distributed

  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  test "the version check refuses a daemon that only speaks the old transcript format" do
    name = :"minga_legacy_api_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)
    on_exit(fn -> if Process.alive?(peer.peer_pid), do: stop_peer_node(peer) end)

    assert {:ok, _} = :erpc.call(peer.node, Application, :ensure_all_started, [:elixir])

    :erpc.call(peer.node, Code, :compile_string, [
      "defmodule MingaAgent.RemoteAPI do\n  def remote_api_version, do: 1\nend"
    ])

    assert {:upgrade_required, {:version_mismatch, 1, current}} =
             ConnectionManager.check_remote_api_version(peer.node)

    assert current == RemoteAPI.remote_api_version()
  end

  test "drain refuses new sessions while allowing an active turn to settle before exit" do
    name = :"minga_drain_e2e_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)

    on_exit(fn ->
      if Process.alive?(peer.peer_pid) do
        try do
          stop_peer_node(peer)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    config_home =
      Path.join(System.tmp_dir!(), "minga-drain-e2e-#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(config_home, "minga"))
    on_exit(fn -> File.rm_rf(config_home) end)

    :erpc.call(peer.node, Application, :load, [:minga])

    :ok =
      :erpc.call(peer.node, Application, :put_all_env, [[minga: Application.get_all_env(:minga)]])

    :erpc.call(peer.node, System, :put_env, [
      [{"XDG_CONFIG_HOME", config_home}, {"XDG_DATA_HOME", Path.join(config_home, "data")}]
    ])

    :erpc.call(peer.node, Minga.Git.Stub, :ensure_table, [])
    :erpc.call(peer.node, Minga.Tool.Installer.Stub, :ensure_table, [])
    {:ok, _started} = :erpc.call(peer.node, Application, :ensure_all_started, [:minga])

    # Verify RemoteAPI.remote_api_version/0 and RemoteAPI.status/0 on the headless peer.
    assert :erpc.call(peer.node, RemoteAPI, :remote_api_version, []) ==
             RemoteAPI.remote_api_version()

    status_before = :erpc.call(peer.node, RemoteAPI, :status, [])
    assert status_before.active_tasks == 0
    assert status_before.draining? == false

    # Start a session with the slow mock provider and send an active turn.
    {:ok, info} =
      :erpc.call(peer.node, RemoteAPI, :start_session, [
        [provider: Minga.Test.SessionSlowMockProvider, session_store_dir: config_home]
      ])

    {:ok, _attach} =
      :erpc.call(peer.node, RemoteAPI, :attach, [
        info.session_id,
        info.token,
        self(),
        [role: :driver]
      ])

    assert :ok =
             :erpc.call(peer.node, RemoteAPI, :send_prompt, [
               info.session_id,
               info.token,
               self(),
               "Do slow work"
             ])

    status_active = :erpc.call(peer.node, RemoteAPI, :status, [])
    assert status_active.active_tasks == 1

    # Monitor the peer node and trigger drain. Use a stop callback that stops :minga and :init.stop(0)
    # on the peer so the peer VM exits cleanly once the active turn settles.
    Node.monitor(peer.node, true)

    assert {:ok, %{draining?: true, mode: :settle}} =
             :erpc.call(peer.node, RemoteAPI, :drain, [[now?: false]])

    # New sessions must be refused immediately while the active turn is still in flight.
    assert {:error, :draining} =
             :erpc.call(peer.node, RemoteAPI, :start_session, [
               [provider: Minga.Test.StubProvider, session_store_dir: config_home]
             ])

    assert {:error, :draining} =
             :erpc.call(peer.node, RemoteAPI, :start_or_get_for_workdir, [
               "/tmp/new-workdir",
               [provider: Minga.Test.StubProvider, session_store_dir: config_home]
             ])

    assert {:error, :draining} =
             :erpc.call(peer.node, SessionManager, :start_session, [
               [provider: Minga.Test.StubProvider]
             ])

    # The peer node must remain alive while the active turn is still running.
    refute_receive {:nodedown, _node}, 200

    # Release the slow mock provider so the active turn completes and persists.
    assert :ok = :erpc.call(peer.node, Session, :abort, [info.pid])

    # Once active work settles, the peer calls System.stop(0) and disconnects cleanly.
    peer_node = peer.node
    assert_receive {:nodedown, ^peer_node}
  end
end
