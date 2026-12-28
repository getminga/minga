defmodule Minga.LSP.SupervisorTest do
  # async: false because the guarded stdio fixture launches a native child process.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.MockLSPServer

  setup do
    diag_name = :"diag_sup_#{System.unique_integer()}"
    sup_name = :"lsp_sup_#{System.unique_integer()}"

    start_supervised!({Diagnostics, name: diag_name})
    start_supervised!({LSPSupervisor, name: sup_name})

    %{supervisor: sup_name, diag_server: diag_name}
  end

  # Subscribes to LSP status events and waits for the handshake to complete.
  # If the handshake already finished before we subscribed, the status check
  # catches it immediately.
  defp await_ready(client) do
    Minga.Events.subscribe(:lsp_status_changed)

    case Client.status(client) do
      :ready ->
        :ok

      _ ->
        {name, root} = Client.server_key(client)
        uri = "file://#{root}"

        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{name: ^name, uri: ^uri, status: :ready}}
    end
  end

  describe "ensure_client/3" do
    test "starts and lists one ready client per server and root", %{supervisor: sup} do
      config = MockLSPServer.server_config()
      root1 = Minga.Test.TempDir.root!()
      root2 = Minga.Test.TempDir.create!()

      {:ok, pid1} = LSPSupervisor.ensure_client(sup, config, root1)
      {:ok, pid2} = LSPSupervisor.ensure_client(sup, config, root2)
      await_ready(pid1)
      await_ready(pid2)

      assert {:ok, ^pid1} = LSPSupervisor.ensure_client(sup, config, root1)
      assert {:ok, ^pid2} = LSPSupervisor.ensure_client(sup, config, root2)

      assert pid1 != pid2
      assert Client.server_key(pid1) == {:mock_lsp, root1}
      assert Client.server_key(pid2) == {:mock_lsp, root2}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root1}) == {:ok, pid1}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root2}) == {:ok, pid2}
      assert Enum.sort(LSPSupervisor.all_clients(sup)) == Enum.sort([pid1, pid2])
    end

    test "returns error for unavailable server", %{supervisor: sup} do
      config = %Minga.LSP.ServerConfig{
        name: :nonexistent,
        command: "definitely_not_a_binary_#{System.unique_integer()}"
      }

      assert {:error, :not_available} = LSPSupervisor.ensure_client(sup, config, "/tmp")
    end

    test "a real launch failure leaves the healthy peer and its supervisor intact", %{
      supervisor: sup
    } do
      dir = Minga.Test.TempDir.create!()
      events = :"lsp_start_failure_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      Minga.Events.subscribe(:lsp_status_changed, events)

      root = Path.join(dir, "missing project")
      uri = Minga.LSP.SyncServer.path_to_uri(dir) <> "/missing%20project"
      config = MockLSPServer.server_config()
      {:ok, peer} = LSPSupervisor.ensure_client(sup, config, dir)
      await_ready(peer)

      # Port creation can succeed before the child discovers that the project is gone.
      {:ok, doomed} = LSPSupervisor.ensure_client(sup, config, root, events_registry: events)
      doomed_ref = Process.monitor(doomed)

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{
                        name: :mock_lsp,
                        uri: ^uri,
                        status: :crashed,
                        failure: failure
                      }}

      assert failure != nil
      assert_receive {:DOWN, ^doomed_ref, :process, ^doomed, _reason}
      assert LSPSupervisor.find_client(sup, {:mock_lsp, root}) == :not_found
      assert Client.status(peer) == :ready
    end
  end

  test "rejected, malformed or stalled initialization retires only the failed root", %{
    supervisor: sup
  } do
    dir = Minga.Test.TempDir.create!()
    events = :"lsp_init_failure_#{System.unique_integer([:positive])}"
    start_supervised!(Minga.Events.child_spec(name: events))
    Minga.Events.subscribe(:lsp_status_changed, events)
    config = MockLSPServer.server_config()

    failures =
      for mode <- [:reject, :malformed, :stall] do
        root = Path.join(dir, Atom.to_string(mode))
        File.mkdir_p!(root)
        failing = %{config | args: config.args ++ ["--#{mode}-initialize"]}
        {:ok, client} = LSPSupervisor.ensure_client(sup, failing, root, events_registry: events)
        {mode, root, client}
      end

    for {mode, root, client} <- failures do
      uri = "file://#{root}"
      monitor = Process.monitor(client)

      if mode == :stall do
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{uri: ^uri, status: :initializing}}

        send(client, {:request_timeout, 1})
      end

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{
                        uri: ^uri,
                        status: :crashed,
                        failure: {:initialize_failed, reason}
                      }}

      case mode do
        :reject -> assert %{"message" => "Initialization rejected"} = reason
        :malformed -> assert reason == :invalid_response
        :stall -> assert reason == :timeout
      end

      assert_receive {:DOWN, ^monitor, :process, ^client, _reason}

      assert LSPSupervisor.find_client(sup, {:mock_lsp, root}) == :not_found
    end
  end

  test "retry reopens documents for the named server root, not a peer root", %{
    supervisor: sup
  } do
    dir = Minga.Test.TempDir.create!()
    id = System.unique_integer([:positive])
    events = :"lsp_retry_events_#{id}"
    buffers = :"lsp_retry_buffers_#{id}"
    sync = :"lsp_retry_sync_#{id}"
    table = :"lsp_retry_table_#{id}"
    start_supervised!(Minga.Events.child_spec(name: events))
    start_supervised!({Registry, keys: :unique, name: buffers})
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
    Minga.Events.subscribe(:lsp_document_synced, events)
    Minga.Events.subscribe(:lsp_status_changed, events)

    config = %{MockLSPServer.server_config() | root_markers: ["mix.exs"]}

    start_supervised!(
      {Minga.LSP.SyncServer,
       name: sync,
       table: table,
       options_server: options,
       lsp_supervisor: sup,
       buffer_registry: buffers,
       events_registry: events,
       servers_for: fn :elixir -> [config] end}
    )

    [{root, wanted}, {_peer_root, peer}] =
      for folder <- ["failed", "peer"] do
        root = Path.join(dir, folder)
        File.mkdir_p!(root)
        File.write!(Path.join(root, "mix.exs"), "")
        path = Path.join(root, "sample.ex")
        File.write!(path, "IO.puts(:ok)")

        buffer =
          start_supervised!(
            {Minga.Buffer.Process,
             name: {:via, Registry, {buffers, path}}, file_path: path, events_registry: events},
            id: {:buffer, folder}
          )

        {root, buffer}
      end

    :ok = Minga.LSP.SyncServer.retry_client({:mock_lsp, root}, sync)

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^wanted, client: client}}}

    assert Client.server_key(client) == {:mock_lsp, root}
    assert Minga.LSP.SyncServer.clients_for_buffer(wanted, table) == [client]
    assert Minga.LSP.SyncServer.clients_for_buffer(peer, table) == []
    assert LSPSupervisor.all_clients(sup) == [client]

    # A replacement can be ready while the sync registry has not reattached the buffer yet.
    true = Minga.LSP.SyncServer.remove_buffer(wanted, table)
    ref = make_ref()
    uri = "file://#{root}"
    :ok = Minga.LSP.SyncServer.reconcile_recovery({:mock_lsp, root}, ref, sync)

    assert_receive {:minga_event, :lsp_status_changed,
                    %Minga.Events.LspStatusEvent{
                      uri: ^uri,
                      status: :ready,
                      reconciliation_ref: ^ref
                    }}

    assert Minga.LSP.SyncServer.clients_for_buffer(wanted, table) == [client]
    assert Minga.LSP.SyncServer.clients_for_buffer(peer, table) == []

    key = {:mock_lsp, root}
    :ok = Minga.LSP.SyncServer.stop_clients([key], events, sync)
    Call.state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found

    :ok = Minga.LSP.SyncServer.retry_client(key, sync)
    :ok = Minga.LSP.SyncServer.stop_clients([key], events, sync)
    Call.state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found
  end

  test "idle shutdown waits for requests, resumes a visible source, and respects an explicit project stop",
       %{supervisor: sup} do
    root = Minga.Test.TempDir.create!()
    path = Path.join(root, "sample.ex")
    File.write!(path, "IO.puts(:ok)")
    id = System.unique_integer([:positive])
    events = :"lsp_idle_events_#{id}"
    buffers = :"lsp_idle_buffers_#{id}"
    sync = :"lsp_idle_sync_#{id}"
    table = :"lsp_idle_table_#{id}"

    start_supervised!(Minga.Events.child_spec(name: events))
    start_supervised!({Registry, keys: :unique, name: buffers})
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})
    assert {:ok, 80} = Minga.Config.Options.set(options, :lsp_idle_timeout_ms, 80)
    Minga.Events.subscribe(:lsp_document_synced, events)
    Minga.Events.subscribe(:lsp_visibility_requested, events)

    config = MockLSPServer.server_config()

    child =
      {Minga.LSP.SyncServer,
       name: sync,
       table: table,
       options_server: options,
       lsp_supervisor: sup,
       buffer_registry: buffers,
       events_registry: events,
       servers_for: fn :elixir -> [config] end}

    coordinator = start_supervised!(child)
    assert_receive {:minga_event, :lsp_visibility_requested, %{coordinator: ^coordinator}}

    buffer =
      start_supervised!(
        {Minga.Buffer.Process,
         name: {:via, Registry, {buffers, path}}, file_path: path, events_registry: events}
      )

    visible = MapSet.new([buffer])
    hidden = MapSet.new()
    key = {:mock_lsp, root}
    Minga.LSP.SyncServer.set_visible_buffers(visible, sync)
    :ok = Minga.LSP.SyncServer.open_document(buffer, sync, false)
    assert LSPSupervisor.find_client(sup, key) == :not_found

    :ok = Minga.LSP.SyncServer.open_document(buffer, sync)

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^buffer, client: client}}}

    other_path = Path.join(root, "another.ex")
    File.write!(other_path, "IO.puts(:other)")

    other =
      start_supervised!(
        {Minga.Buffer.Process,
         name: {:via, Registry, {buffers, other_path}},
         file_path: other_path,
         events_registry: events},
        id: :other_source
      )

    Minga.Events.broadcast(
      :buffer_opened,
      %Minga.Events.BufferEvent{buffer: other, path: other_path},
      events
    )

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^other, client: ^client}}}

    :ok = stop_supervised(Minga.LSP.SyncServer)
    replacement = start_supervised!(child)
    assert_receive {:minga_event, :lsp_visibility_requested, %{coordinator: ^replacement}}
    Minga.LSP.SyncServer.set_visible_buffers(visible, sync)
    Call.state(sync)
    assert Minga.LSP.SyncServer.clients_for_buffer(buffer, table) == [client]
    assert Minga.LSP.SyncServer.clients_for_buffer(other, table) == [client]

    assert %{idle_owner: {^replacement, _}, idle_timeout_ms: 0, idle_timer: nil} =
             Call.state(client)

    ref = Client.request(client, "mock/stall", %{})
    assert {:ok, _} = Client.request_sync(client, "mock/transcript", %{})
    Minga.LSP.SyncServer.set_visible_buffers(hidden, sync)
    Call.state(sync)

    assert %{idle_owner: {^replacement, _}, idle_timeout_ms: 80, idle_timer: nil} =
             Call.state(client)

    monitor = Process.monitor(client)
    Client.cancel_request(client, ref)
    assert_receive {:DOWN, ^monitor, :process, ^client, {:shutdown, :idle}}
    assert Client.request_sync(client, "mock/transcript", %{}) == {:error, :client_exited}

    :ok = stop_supervised(Minga.LSP.SyncServer)
    # Hold the retiring journal entry in the gap before DOWN without racing an OS shutdown.
    journal = Minga.LSP.Client.Metadata.idle_journal(GenServer.whereis(sup))
    assert :ets.lookup(journal, key) == [{key, client}]

    retiring =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :finish_shutdown -> :ok
           end
         end}
      )

    :ets.insert(journal, {key, retiring})

    replacement = start_supervised!(child)
    assert_receive {:minga_event, :lsp_visibility_requested, %{coordinator: ^replacement}}
    Minga.LSP.SyncServer.set_visible_buffers(visible, sync)
    Call.state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found
    send(retiring, :finish_shutdown)

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^buffer, client: resumed}}}

    refute resumed == client
    assert Minga.LSP.SyncServer.clients_for_buffer(buffer, table) == [resumed]

    untouched_path = Path.join(root, "untouched.ex")
    File.write!(untouched_path, "IO.puts(:untouched)")

    untouched =
      start_supervised!(
        {Minga.Buffer.Process,
         name: {:via, Registry, {buffers, untouched_path}},
         file_path: untouched_path,
         events_registry: events},
        id: :untouched_source
      )

    Minga.LSP.SyncServer.restart_running_clients(sync)

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{buffer: ^buffer, client: after_wake}}}

    refute after_wake == resumed
    assert Minga.LSP.SyncServer.clients_for_buffer(buffer, table) == [after_wake]
    assert Minga.LSP.SyncServer.clients_for_buffer(untouched, table) == []
    after_wake_monitor = Process.monitor(after_wake)
    assert {:ok, 300_000} = Minga.Config.Options.set(options, :lsp_idle_timeout_ms, 300_000)
    Minga.LSP.SyncServer.set_visible_buffers(hidden, sync)

    # The first client already exercised natural expiry. Deliver this client's armed timer directly.
    timer =
      HandledObserver.await(after_wake, fn
        %{idle_timer: ref} when is_reference(ref) -> ref
        _state -> nil
      end)

    assert is_integer(Process.cancel_timer(timer))
    send(after_wake, {:timeout, timer, :idle_shutdown})
    assert_receive {:DOWN, ^after_wake_monitor, :process, ^after_wake, {:shutdown, :idle}}

    Minga.LSP.SyncServer.stop_project(root, events, sync)
    assert_receive {:lsp_project_stopped, []}
    Minga.LSP.SyncServer.set_visible_buffers(visible, sync)
    Minga.LSP.SyncServer.restart_running_clients(sync)
    Call.state(sync)
    assert LSPSupervisor.find_client(sup, key) == :not_found
  end

  describe "all_clients/1" do
    test "returns empty list when no clients", %{supervisor: sup} do
      assert LSPSupervisor.all_clients(sup) == []
    end
  end
end
