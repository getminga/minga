defmodule Minga.LSP.SyncServerRestartTest do
  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.RootDetector
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.MockLSPServer

  @filetype :sync_restart_mock
  @root_marker "sync-restart-root"

  # Each test owns its LSP supervisor, diagnostics store, event bus, options and SyncServer.
  # A restart or a client crash here never touches the application's singletons.
  setup context do
    dir = Minga.Test.TempDir.create!()
    id = System.unique_integer([:positive])
    events = :"sync_restart_events_#{id}"
    start_supervised!(Events.child_spec(name: events))
    options = start_supervised!({Options, name: nil, events_registry: events}, id: :options)
    {:ok, true} = Options.set(options, :lsp_auto_start, true)
    diagnostics = start_supervised!({Diagnostics, name: :"sync_restart_diag_#{id}"})
    lsp_supervisor = :"sync_restart_lsp_#{id}"
    start_supervised!({LSPSupervisor, name: lsp_supervisor})

    File.write!(Path.join(dir, @root_marker), "")
    incremental_sync = Map.get(context, :incremental_sync, false)
    server_config = MockLSPServer.server_config(incremental_sync: incremental_sync)
    config = %{server_config | root_markers: [@root_marker]}
    path = Path.join(dir, "document.txt")
    File.write!(path, "hello")
    root = RootDetector.find_root(path, config.root_markers)

    Events.subscribe(:lsp_status_changed, events)
    Events.subscribe(:lsp_document_synced, events)

    {:ok, client} =
      LSPSupervisor.ensure_client(lsp_supervisor, config, root,
        diagnostics: diagnostics,
        events_registry: events
      )

    await_ready()

    sync = %{
      name: :"sync_restart_server_#{id}",
      table: :"sync_restart_registry_#{id}",
      events: events,
      options: options,
      lsp_supervisor: lsp_supervisor,
      config: config
    }

    start_sync_server(sync)

    buffer =
      start_supervised!(
        {BufferProcess, events_registry: events, file_path: path, filetype: @filetype},
        id: :buffer
      )

    uri = SyncServer.path_to_uri(path)
    Events.broadcast(:buffer_opened, %Events.BufferEvent{buffer: buffer, path: path}, events)
    sync_server(sync)
    assert SyncServer.clients_for_buffer(buffer, sync.table) == [client]

    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{client: ^client, buffer: ^buffer, uri: ^uri, lsp_version: 1}} =
                      synced}

    %{sync: sync, client: client, buffer: buffer, uri: uri, synced: synced, dir: dir}
  end

  describe "SyncServer restart" do
    test "catches up a queued open that the client finishes after restart", ctx do
      %{sync: sync, client: client} = ctx
      :ok = :sys.suspend(client)

      {other, uri} =
        try do
          {other, uri} = open_other_buffer(ctx, await_sync?: false)
          :ok = stop_supervised!(:sync_server)
          :ok = BufferProcess.insert_text(other, "new")
          Call.state(other)
          start_sync_server(sync)
          assert SyncServer.clients_for_buffer(other, sync.table) == []
          {other, uri}
        after
          :ok = :sys.resume(client)
        end

      assert_receive {:minga_event, :lsp_document_synced,
                      %{context: %{buffer: ^other, uri: ^uri, lsp_version: 2}}}

      assert SyncServer.clients_for_buffer(other, sync.table) == [client]

      assert transcript_versions(transcript(client), uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]
    end

    test "a queued sync event cannot reopen a buffer after its close event", ctx do
      %{sync: sync, client: client, buffer: buffer, uri: uri, synced: synced} = ctx
      :ok = :sys.suspend(client)

      try do
        # The publisher can still be stopping the buffer while the client has yet to process didClose.
        Events.broadcast(
          :buffer_closed,
          %Events.BufferClosedEvent{buffer: buffer, path: BufferProcess.file_path(buffer)},
          sync.events
        )

        Events.broadcast(:lsp_document_synced, synced, sync.events)
        sync_server(sync)
        assert SyncServer.clients_for_buffer(buffer, sync.table) == []
      after
        :ok = :sys.resume(client)
      end

      refute Map.has_key?(transcript(client)["documents"], uri)
    end

    test "reattaches open buffers without reopening, catches up edits, and monitors the client",
         ctx do
      %{sync: sync, client: client, buffer: buffer, uri: uri} = ctx
      {other, other_uri} = open_other_buffer(ctx)
      assert SyncServer.clients_for_buffer(other, sync.table) == [client]

      :ok = stop_supervised!(:sync_server)
      :ok = BufferProcess.insert_text(buffer, "a")
      Call.state(buffer)
      start_sync_server(sync)
      sync_server(sync)

      assert SyncServer.clients_for_buffer(buffer, sync.table) == [client]
      assert SyncServer.clients_for_buffer(other, sync.table) == [client]

      :ok = BufferProcess.insert_text(buffer, "b")
      :ok = BufferProcess.insert_text(other, "y")
      flush_changes(sync, buffer, client)
      flush_changes(sync, other, client)

      current = transcript(client)

      assert transcript_versions(current, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2},
               {"textDocument/didChange", 3}
             ]

      assert transcript_versions(current, other_uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      assert current["documents"][uri]["text"] == BufferProcess.content(buffer)
      assert current["documents"][other_uri]["text"] == BufferProcess.content(other)

      :ok = DynamicSupervisor.terminate_child(sync.lsp_supervisor, client)
      assert_detached(sync, [buffer, other])
    end
  end

  describe "client framing-limit failure" do
    @tag :capture_log
    test "the replacement client reopens attached documents with current content", ctx do
      %{sync: sync, client: client, buffer: buffer, uri: uri} = ctx

      :ok = BufferProcess.insert_text(buffer, "x")
      flush_changes(sync, buffer, client)

      replacement = fail_client(ctx)
      assert_reopened(sync, buffer, replacement)
      assert transcript(replacement)["documents"][uri]["text"] == BufferProcess.content(buffer)

      :ok = BufferProcess.insert_text(buffer, "y")
      flush_changes(sync, buffer, replacement)

      current = transcript(replacement)

      assert transcript_versions(current, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      assert current["documents"][uri]["text"] == BufferProcess.content(buffer)
    end

    @tag :capture_log
    @tag incremental_sync: true
    test "incremental recovery sends a queued edit once and still propagates undo", ctx do
      %{sync: sync, client: client, buffer: buffer, uri: uri} = ctx
      capture = :"sync_restart_capture_#{System.unique_integer([:positive])}"
      start_supervised!(Events.child_spec(name: capture), id: :capture_events)
      Events.subscribe(:buffer_changed, capture)
      {other, other_uri} = open_other_buffer(ctx, events: capture)

      :ok = BufferProcess.insert_text(buffer, "x")
      :ok = BufferProcess.break_undo_coalescing(buffer)
      flush_changes(sync, buffer, client)
      assert transcript(client)["documents"][uri]["text"] == "xhello"

      :ok = BufferProcess.insert_text(other, "a")
      queue_without_debounce(sync, receive_change(other))
      assert transcript(client)["documents"][other_uri]["text"] == "other"

      replacement = fail_client(ctx)
      assert_reopened(sync, buffer, replacement)
      assert_reopened(sync, other, replacement)
      reopened = transcript(replacement)
      assert reopened["documents"][uri]["text"] == "xhello"
      assert reopened["documents"][other_uri]["text"] == "aother"

      # Undo returns the first buffer to the revision it had before the replacement opened it.
      assert :ok = BufferProcess.undo(buffer)
      :ok = BufferProcess.insert_text(other, "b")
      send(sync.name, {:minga_event, :buffer_changed, receive_change(other)})
      flush_changes(sync, buffer, replacement)
      flush_changes(sync, other, replacement)

      current = transcript(replacement)
      assert BufferProcess.content(buffer) == "hello"
      assert current["documents"][uri]["text"] == "hello"

      assert transcript_versions(current, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      events =
        for %{"uri" => ^other_uri} = event <- current["events"],
            do: {event["method"], event["version"], event["changeKind"]}

      assert events == [
               {"textDocument/didOpen", 1, nil},
               {"textDocument/didChange", 2, "incremental"}
             ]

      assert current["documents"][other_uri]["text"] == BufferProcess.content(other)
    end
  end

  defp receive_change(buffer) do
    assert_receive {:minga_event, :buffer_changed,
                    %Events.BufferChangedEvent{buffer: ^buffer} = event}

    event
  end

  # The buffer publishes this real edit on a private registry, so SyncServer never arms
  # a timer for it. Stage the pending delta directly to exercise the crash-before-flush path.
  defp queue_without_debounce(sync, %Events.BufferChangedEvent{
         buffer: buffer,
         version: version,
         sequence: sequence,
         delta: %Minga.Buffer.EditDelta{} = delta
       }) do
    Call.replace_state(sync.name, fn state ->
      %{
        state
        | pending_changes: Map.put(state.pending_changes, buffer, {version, [{sequence, delta}]}),
          pending_sequences: Map.put(state.pending_sequences, buffer, sequence)
      }
    end)
  end

  defp open_other_buffer(%{dir: dir, sync: sync, client: client}, opts \\ []) do
    events = Keyword.get(opts, :events, sync.events)
    await_sync? = Keyword.get(opts, :await_sync?, true)
    path = Path.join(dir, "other.txt")
    File.write!(path, "other")

    buffer =
      start_supervised!(
        {BufferProcess, events_registry: events, file_path: path, filetype: @filetype},
        id: :other_buffer
      )

    uri = SyncServer.path_to_uri(path)
    Events.broadcast(:buffer_opened, %Events.BufferEvent{buffer: buffer, path: path}, sync.events)
    sync_server(sync)

    if await_sync? do
      assert_receive {:minga_event, :lsp_document_synced,
                      %{context: %{client: ^client, buffer: ^buffer, uri: ^uri, lsp_version: 1}}}
    end

    {buffer, uri}
  end

  defp start_sync_server(sync) do
    config = sync.config

    start_supervised!(
      {SyncServer,
       name: sync.name,
       table: sync.table,
       events_registry: sync.events,
       options_server: sync.options,
       lsp_supervisor: sync.lsp_supervisor,
       servers_for: fn
         @filetype -> [config]
         _filetype -> []
       end},
      id: :sync_server
    )
  end

  # SyncServer detaches buffers when it handles the client's DOWN, which the runtime sends. The answer is in its
  # attachment table rather than its state, so the table is read again after each message the server handles.
  defp assert_detached(sync, buffers) do
    HandledObserver.await_any([sync.name], fn ->
      Enum.all?(buffers, &(SyncServer.clients_for_buffer(&1, sync.table) == []))
    end)
  end

  defp sync_server(sync) do
    Call.state(sync.name)
    :ok
  end

  # Flushes the debounced change now, then waits until the client wrote it to the server.
  defp flush_changes(sync, buffer, client) do
    Call.state(buffer)
    sync_server(sync)
    send(sync.name, {:flush_did_change, buffer})
    sync_server(sync)
    Call.state(client)
    :ok
  end

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}
    transcript
  end

  defp transcript_versions(transcript, uri) do
    for %{"uri" => ^uri} = event <- transcript["events"],
        do: {event["method"], event["version"]}
  end

  defp fail_client(%{sync: sync, client: client}) do
    key = Client.server_key(client)
    ref = Process.monitor(client)

    # Exercise the successful recovery ordering: the new client is available
    # when SyncServer handles the old client's real monitor message.
    :ok = :sys.suspend(sync.name)

    try do
      _request = Client.request(client, "mock/oversized_frame", %{})

      assert_receive {:DOWN, ^ref, :process, ^client,
                      {:framing_error, {:body_too_large, 60_000_000}}}

      await_ready()
      assert {:ok, replacement} = LSPSupervisor.find_client(sync.lsp_supervisor, key)
      refute replacement == client
      replacement
    after
      :ok = :sys.resume(sync.name)
    end
  end

  defp assert_reopened(sync, buffer, replacement) do
    assert_receive {:minga_event, :lsp_document_synced,
                    %{context: %{client: ^replacement, buffer: ^buffer, lsp_version: 1}}}

    assert SyncServer.clients_for_buffer(buffer, sync.table) == [replacement]
  end

  defp await_ready do
    assert_receive {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}}
  end
end
