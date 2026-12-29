defmodule Minga.Remote.CLITest do
  # Uses Application env and a real distributed peer node, so this file must stay serial.
  use ExUnit.Case, async: false

  @moduletag :heavy

  import ExUnit.CaptureIO
  import Minga.Test.DistributedCase

  alias Minga.Remote.Bootstrap
  alias Minga.Remote.CLI
  alias Minga.Remote.ControlEndpoint

  defmodule StubEditor do
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(parent), do: GenServer.start_link(__MODULE__, parent, name: MingaEditor)

    @impl GenServer
    def init(parent), do: {:ok, parent}

    @impl GenServer
    def handle_call({:terminal_attach, _, _, _} = command, _from, parent) do
      send(parent, command)
      {:reply, :ok, parent}
    end
  end

  defmodule StubBootstrap do
    @spec attach(Minga.Remote.SessionURL.t()) :: {:ok, Bootstrap.attach_result()}
    def attach(url) do
      {:ok,
       %Bootstrap{
         server_name: url.host,
         remote_node: :"minga_server@#{url.host}",
         session_id: "session-work",
         pid: self(),
         token: "token",
         workdir: url.path
       }}
    end

    @spec sessions(Minga.Remote.SessionURL.t()) :: {:ok, [Bootstrap.session_row()]}
    def sessions(_url) do
      {:ok, [%{session_id: "session-work", workdir: "/work/app", status: :idle, recent: "hello"}]}
    end

    @spec kill_session(Minga.Remote.SessionURL.t()) :: :ok
    def kill_session(_url), do: :ok

    @spec setup(String.t(), keyword()) :: {:ok, map()}
    def setup(target, _opts) do
      {:ok,
       %{
         server_name: target,
         node: :"minga_server@100.64.0.12",
         version: "0.1.0-dev.3442",
         remote_api_version: 1
       }}
    end

    @spec status(String.t() | nil, keyword()) :: {:ok, [map()]}
    def status(_host, _opts) do
      {:ok,
       [
         %{
           name: "devbox",
           node: :"minga_server@100.64.0.12",
           status: :connected,
           local_version: Minga.version(),
           remote_version: "0.1.0-dev.3442",
           remote_api_version: 1,
           compatible?: true,
           active_tasks: 1,
           session_count: 2,
           draining?: false,
           uptime_seconds: 3_665
         }
       ]}
    end

    @spec upgrade(String.t(), keyword()) :: {:ok, map()}
    def upgrade(target, _opts) do
      {:ok,
       %{
         server_name: target,
         node: :"minga_server@100.64.0.12",
         version: "0.1.0-dev.3450",
         remote_api_version: 1,
         drained?: true
       }}
    end

    @spec restart(String.t(), keyword()) :: :ok
    def restart(_target, _opts), do: :ok

    @spec stop(String.t(), keyword()) :: :ok
    def stop(_target, _opts), do: :ok

    @spec logs(String.t(), keyword()) :: :ok
    def logs(_target, _opts), do: :ok
  end

  setup do
    old = Application.get_env(:minga, :remote_bootstrap)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :remote_bootstrap, StubBootstrap)

    on_exit(fn ->
      if old == nil do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.delete_env(:minga, :remote_bootstrap)
      else
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        Application.put_env(:minga, :remote_bootstrap, old)
      end

      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.delete_env(:minga, :pending_remote_attach)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.delete_env(:minga, :local_control_endpoint_path)
    end)

    :ok
  end

  test "attach bootstraps and stores pending remote attach metadata" do
    assert {:ok, result} = CLI.attach("ssh://devbox/work/app")
    assert result.session_id == "session-work"
    assert result.workdir == "/work/app"
    assert Application.get_env(:minga, :pending_remote_attach) == result
  end

  test "sessions prints remote session rows without launching editor" do
    output = capture_io(fn -> assert :ok = CLI.sessions("ssh://devbox") end)

    assert output =~ "session-work"
    assert output =~ "/work/app"
    assert output =~ "idle"
  end

  test "connect_pending_editor_attach sends the exact editor command and clears pending metadata" do
    start_supervised!({StubEditor, self()})

    result = %Bootstrap{
      server_name: "devbox",
      remote_node: :minga_server@devbox,
      session_id: "session-work",
      pid: self(),
      token: "token",
      workdir: "/work/app"
    }

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :pending_remote_attach, result)

    assert :ok = CLI.connect_pending_editor_attach()

    assert_receive {:terminal_attach, {"session-work", "devbox"}, pid, "token"}
    assert pid == self()
    refute Application.get_env(:minga, :pending_remote_attach)
  end

  defp start_control_node do
    unless Node.alive?() do
      {_output, 0} = System.cmd("epmd", ["-daemon"])
    end

    ensure_local_node()
  end

  test "detach uses the local control endpoint to reach the running editor node" do
    :ok = start_control_node()

    peer_name = :"minga_editor_control_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(peer_name)
    on_exit(fn -> stop_peer_node(peer) end)

    control_path =
      Path.join(System.tmp_dir!(), "minga-control-#{System.unique_integer([:positive])}.node")

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :local_control_endpoint_path, control_path)
    File.write!(control_path, "#{peer.node}\n")
    on_exit(fn -> File.rm(control_path) end)

    {:ok, _editor_pid} =
      :erpc.call(peer.node, Minga.Test.RemoteControlEditor, :start_link, [self()])

    output = capture_io(fn -> assert :ok = CLI.detach() end)
    assert output =~ "Detached local frontend"
    assert_receive :detached
  end

  @tag :tmp_dir
  test "an older editor cannot remove a replacement VM's endpoint", %{tmp_dir: dir} do
    :ok = start_control_node()
    name = :"minga_replacement_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)
    on_exit(fn -> stop_peer_node(peer) end)
    file = Path.join(dir, "control.node")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :local_control_endpoint_path, file)

    :ok =
      :erpc.call(peer.node, Application, :put_env, [:minga, :local_control_endpoint_path, file])

    assert :ok = ControlEndpoint.publish_current_node()
    assert :ok = :erpc.call(peer.node, ControlEndpoint, :publish_current_node, [])
    assert :ok = ControlEndpoint.clear_current_node()
    assert ControlEndpoint.read_node() == {:ok, peer.node}
    assert :ok = :erpc.call(peer.node, ControlEndpoint, :clear_current_node, [])
    assert {:error, :not_found} = ControlEndpoint.read_node()

    # Separate port mappers can host the very same node name. A replacement
    # with that name is still a different publisher.
    assert :ok = ControlEndpoint.publish_current_node()
    replacement = "#{node()}\n#{Base.encode16(:crypto.strong_rand_bytes(16))}\n"
    File.write!(file, replacement)
    assert :ok = ControlEndpoint.clear_current_node()
    assert File.read!(file) == replacement
    assert ControlEndpoint.read_node() == {:ok, node()}
  end

  test "detach reports a clear error when no local control endpoint exists" do
    control_path =
      Path.join(
        System.tmp_dir!(),
        "missing-minga-control-#{System.unique_integer([:positive])}.node"
      )

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :local_control_endpoint_path, control_path)

    assert {:error, message} = CLI.detach()
    assert message =~ "no local frontend control endpoint available"
  end

  test "kill-session delegates to bootstrap and prints confirmation" do
    output = capture_io(fn -> assert :ok = CLI.kill_session("ssh://devbox/work/app") end)

    assert output =~ "Stopped remote session"
    assert output =~ "/work/app"
  end

  test "remote subcommands delegate to bootstrap and format output" do
    setup_out = capture_io(fn -> assert :ok = CLI.remote({:setup, "devbox", []}) end)
    assert setup_out =~ "Configured devbox"
    assert setup_out =~ "remote_api_version 1"

    status_out = capture_io(fn -> assert :ok = CLI.remote({:status, nil, []}) end)
    assert status_out =~ "devbox"
    assert status_out =~ "connected"
    assert status_out =~ "active_tasks=1"
    assert status_out =~ "1h 1m 5s"

    upgrade_out =
      capture_io(fn -> assert :ok = CLI.remote({:upgrade, "devbox", [now?: true]}) end)

    assert upgrade_out =~ "Upgraded devbox"
    assert upgrade_out =~ "drained and started"

    restart_out = capture_io(fn -> assert :ok = CLI.remote({:restart, "devbox", []}) end)
    assert restart_out =~ "Restarted remote daemon"

    stop_out = capture_io(fn -> assert :ok = CLI.remote({:stop, "devbox", []}) end)
    assert stop_out =~ "Stopped remote daemon"

    assert :ok = CLI.remote({:logs, "devbox", []})
  end
end
