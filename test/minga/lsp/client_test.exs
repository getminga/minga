defmodule Minga.LSP.ClientTest do
  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Buffer.EffectAdmission
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TextSnapshot
  alias Minga.Diagnostics
  alias Minga.LSP.Client
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.MockLSPServer

  @uri "file:///tmp/test.ex"

  setup_all do
    Minga.Events.subscribe(:lsp_status_changed)

    shared_diag =
      start_supervised!(
        {Diagnostics, name: :"diag_shared_#{System.unique_integer()}"},
        id: :shared_diag
      )

    shared_client =
      start_supervised!(
        {Client,
         server_config: MockLSPServer.server_config(report_cancellations: true),
         root_path: Minga.Test.TempDir.root!(),
         diagnostics: shared_diag},
        id: :shared_client
      )

    wait_until_ready(shared_client)

    %{shared_client: shared_client, shared_diag: shared_diag}
  end

  setup [:start_diagnostics, :start_default_client]

  defp start_diagnostics(context) do
    Minga.Events.subscribe(:lsp_status_changed)

    if use_shared_client?(context) do
      %{diag_server: context.shared_diag}
    else
      diag_server = start_supervised!({Diagnostics, name: :"diag_#{System.unique_integer()}"})
      %{diag_server: diag_server}
    end
  end

  defp use_shared_client?(context) do
    not (Map.get(context, :custom_client, false) or
           Map.get(context, :request_configuration, false) or
           Map.get(context, :request_unknown, false) or
           Map.get(context, :show_message_request, false) or
           Map.get(context, :empty_diagnostics, false) or
           Map.has_key?(context, :position_encoding) or
           Map.has_key?(context, :server_settings))
  end

  # These tests start their own client to control startup or select a different destination.
  defp start_default_client(%{custom_client: true}), do: :ok

  defp start_default_client(%{diag_server: diag_server} = context) do
    if use_shared_client?(context) do
      %{client: context.shared_client}
    else
      server_settings = Map.get(context, :server_settings, %{})

      server_config =
        MockLSPServer.server_config(
          request_configuration: Map.get(context, :request_configuration, false),
          request_unknown: Map.get(context, :request_unknown, false),
          show_message_request: Map.get(context, :show_message_request, false),
          position_encoding: Map.get(context, :position_encoding, "utf-8"),
          empty_diagnostics: Map.get(context, :empty_diagnostics, false),
          settings: server_settings
        )

      if Map.get(context, :request_configuration, false) or
           Map.get(context, :request_unknown, false) or
           Map.get(context, :show_message_request, false) do
        Minga.Events.subscribe(:diagnostics_updated)
      end

      client =
        start_supervised!(
          {Client,
           server_config: server_config,
           root_path: Minga.Test.TempDir.root!(),
           diagnostics: diag_server}
        )

      wait_until_ready(client)

      %{client: client}
    end
  end

  test "a stopped queued follow-on command is refused at server dispatch", %{client: client} do
    admission = EffectAdmission.new(self(), "after-last-file", client, :lsp_command)

    :sys.suspend(client)
    params = %{"command" => "fixture.afterEdit", "arguments" => []}
    task = Task.async(fn -> Client.execute_admitted_command(client, params, admission, 2_000) end)

    assert :not_claimed = EffectAdmission.seal(admission)
    :sys.resume(client)
    assert {:error, :stopped} = Task.await(task, wait_timeout())
    refute_received {:live_effect_settled, _, _, :dispatched}
  end

  describe "initialize handshake" do
    @tag custom_client: true
    test "uses the supervised diagnostics service by default" do
      uri = "file:///tmp/default-diagnostics-#{System.unique_integer([:positive])}.ex"
      Minga.Events.subscribe(:diagnostics_updated)

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(), root_path: Minga.Test.TempDir.root!()},
            id: :default_diagnostics_lsp_client
          )
        )

      wait_until_ready(client)

      Client.did_open(client, uri, "elixir", "content")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}}

      assert [_diagnostic] = Diagnostics.for_uri(uri)
      Client.did_close(client, uri)
      _state = Call.state(client)
      assert Diagnostics.for_uri(uri) == []
    end

    @tag custom_client: true
    test "negotiates server metadata even when stderr is noisy", %{diag_server: diag_server} do
      root_path = Minga.Test.TempDir.create!()

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(stderr_banner: true),
             root_path: root_path,
             diagnostics: diag_server},
            id: :stderr_lsp_client
          )
        )

      wait_until_ready(client)

      caps = Client.capabilities(client)

      assert Client.status(client) == :ready
      assert caps["textDocumentSync"]["openClose"] == true
      assert Client.encoding(client) == :utf8
      assert Client.server_name(client) == :mock_lsp
    end
  end

  describe "document sync" do
    @tag position_encoding: "utf-16"
    test "opening stores diagnostics with the negotiated UTF-16 encoding and closing clears them",
         %{
           client: client,
           diag_server: diag_server
         } do
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(client, @uri, "elixir", "\"héllo wörld\" <> undefined_var\n")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}}

      assert Client.encoding(client) == :utf16
      assert [diag] = Diagnostics.for_uri(diag_server, @uri)
      assert diag.encoding == :utf16
      assert diag.severity == :warning
      assert diag.message == "mock warning on line 1"
      assert diag.source == "mock_lsp"
      assert diag.code == "W001"
      assert diag.range.start_line == 0
      assert diag.range.start_col == 0
      assert diag.range.end_col == 5

      Client.did_close(client, @uri)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: @uri}}

      assert Diagnostics.for_uri(diag_server, @uri) == []
    end

    @tag empty_diagnostics: true
    test "an explicit zero report survives until close, and a late zero does not recreate it", %{
      client: client,
      diag_server: diag_server
    } do
      Minga.Events.subscribe(:diagnostics_updated)
      assert Diagnostics.snapshot(diag_server, @uri) == {0, []}
      Client.did_open(client, @uri, "elixir", "no findings")
      assert_receive {:minga_event, :diagnostics_updated, %{uri: @uri}}
      assert {revision, [], [{:mock_lsp, ^client}]} = Diagnostics.report(diag_server, @uri)
      assert revision > 0

      Client.did_close(client, @uri)

      for _ <- 1..2 do
        assert_receive {:minga_event, :diagnostics_updated, %{uri: @uri}}
      end

      assert Diagnostics.report(diag_server, @uri) == {0, [], []}

      Client.did_open(client, @uri, "elixir", "no findings")
      assert_receive {:minga_event, :diagnostics_updated, %{uri: @uri}}
      assert {next, [], [{:mock_lsp, ^client}]} = Diagnostics.report(diag_server, @uri)
      assert next > revision
      Client.shutdown(client)
      assert_receive {:minga_event, :diagnostics_updated, %{uri: @uri}}
      assert Diagnostics.report(diag_server, @uri) == {0, [], []}
    end

    @tag custom_client: true
    test "startup sends each queued open once, with the newest text for a buffer", %{
      diag_server: diag_server
    } do
      unbound_uri = "file:///tmp/queued_open.ex"
      buffer_uri = "file:///tmp/queued_buffer_open.ex"
      buffer = self()
      root_path = Minga.Test.TempDir.create!()
      gate = Path.join(root_path, "initialize")
      Minga.Events.subscribe(:diagnostics_updated)

      client =
        start_supervised!(
          {Client,
           server_config: MockLSPServer.server_config(initialize: {:gate, gate}),
           root_path: root_path,
           diagnostics: diag_server}
        )

      Client.did_open(client, unbound_uri, "elixir", "unbound")
      Client.did_open(client, buffer_uri, "elixir", buffer, snapshot("one", 1, 1))
      Client.did_change_incremental(client, buffer_uri, [{2, {0, 0, 0, 0, "x"}}], buffer, 2)
      Client.did_change(client, buffer_uri, buffer, snapshot("three", 3, 3))
      Client.did_change(client, buffer_uri, buffer, snapshot("two", 2, 2))
      assert Client.sync_kind(client) == :full
      assert Client.status(client) == :initializing
      File.touch!(gate)

      wait_until_ready(client)

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^unbound_uri}}

      assert [_diag] = Diagnostics.for_uri(diag_server, unbound_uri)
      transcript = transcript(client)
      assert document_events(transcript, unbound_uri) == [{"textDocument/didOpen", 1}]
      assert document_events(transcript, buffer_uri) == [{"textDocument/didOpen", 1}]
      assert transcript["documents"][unbound_uri]["text"] == "unbound"
      assert transcript["documents"][buffer_uri]["text"] == "three"
      assert :ok = Client.validate_document_version(client, buffer_uri, 1, buffer, 3, 3)
    end

    test "didChange, didSave, and unknown-uri didChange are safe no-ops", %{client: client} do
      Client.did_open(client, @uri, "elixir", "original")
      assert Client.status(client) == :ready

      Client.did_change(client, @uri, "modified")
      assert Client.status(client) == :ready

      Client.did_save(client, @uri)
      assert Client.status(client) == :ready

      Client.did_change(client, "file:///unknown", "text")
      assert Client.status(client) == :ready
    end

    test "two clients publish and clear only their configured diagnostics destination", %{
      client: first_client,
      diag_server: first_diagnostics
    } do
      uri = "file:///tmp/independent-diagnostics-#{System.unique_integer([:positive])}.ex"

      second_diagnostics =
        start_supervised!(
          Supervisor.child_spec(
            {Diagnostics, name: :second_lsp_diagnostics},
            id: :second_lsp_diagnostics
          )
        )

      second_client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(),
             root_path: Minga.Test.TempDir.root!(),
             diagnostics: second_diagnostics},
            id: :second_diagnostics_lsp_client
          )
        )

      wait_until_ready(second_client)
      Minga.Events.subscribe(:diagnostics_updated)

      Client.did_open(first_client, uri, "elixir", "first")
      Client.did_open(second_client, uri, "elixir", "second")

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}}

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{uri: ^uri}}

      assert [_diagnostic] = Diagnostics.for_uri(first_diagnostics, uri)
      assert [_diagnostic] = Diagnostics.for_uri(second_diagnostics, uri)

      Client.did_close(first_client, uri)
      _state = Call.state(first_client)

      assert Diagnostics.for_uri(first_diagnostics, uri) == []
      assert [_diagnostic] = Diagnostics.for_uri(second_diagnostics, uri)
    end

    test "wire versions validate exact revisions and advance on an undo", %{
      client: client
    } do
      uri = unique_uri()
      buffer = self()

      Client.did_open(client, uri, "elixir", buffer, snapshot("original", 42, 10))
      assert Client.validate_document_version(client, uri, 1, buffer, 42, 10) == :ok

      assert Client.validate_document_version(client, uri, 42, buffer, 42, 10) ==
               {:error, :version_mismatch}

      assert Client.validate_document_version(client, uri, 1, buffer, 42, 11) ==
               {:error, :version_mismatch}

      Client.did_change(client, uri, buffer, snapshot("changed", 45, 11))
      assert Client.validate_document_version(client, uri, 2, buffer, 45, 11) == :ok

      assert Client.validate_document_version(client, uri, 1, buffer, 42, 10) ==
               {:error, :version_mismatch}

      # The undo returns the buffer to revision 42, at a later change sequence.
      Client.did_change(client, uri, buffer, snapshot("original", 42, 12))
      assert Client.validate_document_version(client, uri, 3, buffer, 42, 12) == :ok

      # Text read before the text the server holds is not sent again.
      Client.did_change(client, uri, buffer, snapshot("changed", 45, 11))
      Client.did_change(client, uri, buffer, snapshot("original", 42, 12))
      assert Client.validate_document_version(client, uri, 3, buffer, 42, 12) == :ok

      transcript = transcript(client)
      assert transcript["documents"][uri]["text"] == "original"

      assert document_events(transcript, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2},
               {"textDocument/didChange", 3}
             ]
    end

    @tag :capture_log
    test "a missing change makes the client send the buffer's whole text", %{client: client} do
      uri = unique_uri()
      events = :"client_gap_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      buffer = start_supervised!({BufferProcess, content: "hello", events_registry: events})

      Client.did_open(client, uri, "elixir", buffer, BufferProcess.text_snapshot(buffer))
      :ok = BufferProcess.insert_text(buffer, "ab")
      %TextSnapshot{version: revision, sequence: sequence} = BufferProcess.text_snapshot(buffer)

      # The change at `sequence` never arrives, so the next one cannot be applied to the server's text.
      Client.did_change_incremental(
        client,
        uri,
        [{sequence + 1, {0, 0, 0, 0, "zz"}}],
        buffer,
        revision
      )

      transcript = transcript(client)
      assert transcript["documents"][uri]["text"] == "abhello"
      assert Client.validate_document_version(client, uri, 2, buffer, revision, sequence) == :ok
    end

    test "document request admission rejects stale text and names the exact text sent or held", %{
      client: client
    } do
      uri = unique_uri()
      buffer = self()
      Client.did_open(client, uri, "elixir", buffer, snapshot("one", 7, 3))
      method = "mock/document_text"
      params = %{"textDocument" => %{"uri" => uri}}

      assert Client.request_document(
               client,
               uri,
               buffer,
               snapshot("older", 6, 2),
               method,
               params
             ) ==
               {:error, :stale_document}

      # A later revision can name the same text, for example after a save.
      assert {:ok, ref, held} =
               Client.request_document(
                 client,
                 uri,
                 buffer,
                 snapshot("one", 8, 3),
                 method,
                 params
               )

      assert {held.buffer_revision, held.buffer_sequence, held.lsp_version} == {8, 3, 1}
      assert_receive {:lsp_response, ^ref, {:ok, "one"}}

      assert {:ok, ref, context} =
               Client.request_document(
                 client,
                 uri,
                 buffer,
                 snapshot("eleven", 11, 5),
                 method,
                 params
               )

      assert context.client == client
      assert context.buffer == buffer
      assert context.buffer_revision == 11
      assert context.buffer_sequence == 5
      assert context.lsp_version == 2
      assert context.encoding == :utf8
      assert Client.context_current?(context)
      assert_receive {:lsp_response, ^ref, {:ok, "eleven"}}
    end

    test "document request keeps the producing client's secondary snapshots at dispatch", %{
      client: client
    } do
      uri = unique_uri()
      origin = self()
      secondary = start_supervised!({BufferProcess, content: "secondary"})
      secondary_uri = unique_uri()

      on_exit(fn ->
        Client.did_close(client, uri)
        Client.did_close(client, secondary_uri)
        _state = Call.state(client)
      end)

      old = BufferProcess.text_snapshot(secondary)
      Client.did_open(client, secondary_uri, "elixir", secondary, old)
      Client.did_open(client, uri, "elixir", origin, snapshot("one", 7, 3))

      assert {:ok, ref, context} =
               Client.request_document(
                 client,
                 uri,
                 origin,
                 snapshot("one", 7, 3),
                 "mock/document_text",
                 %{"textDocument" => %{"uri" => uri}}
               )

      :ok = BufferProcess.insert_text(secondary, "local_")
      newer = BufferProcess.text_snapshot(secondary)
      Client.did_change(client, secondary_uri, secondary, newer)

      assert :ok =
               Client.validate_document_version(
                 client,
                 secondary_uri,
                 2,
                 secondary,
                 newer.version,
                 newer.sequence
               )

      assert_receive {:lsp_response, ^ref, {:ok, "one"}}

      baseline = Map.fetch!(context.workspace_baselines, secondary_uri)

      assert :ok =
               Minga.LSP.Client.OpenDocument.validate(
                 baseline,
                 1,
                 secondary,
                 old.version,
                 old.sequence
               )

      assert {:error, :version_mismatch} =
               Minga.LSP.Client.OpenDocument.validate(
                 baseline,
                 1,
                 secondary,
                 newer.version,
                 newer.sequence
               )
    end

    test "reopen replaces document identity and resets the wire mapping", %{client: client} do
      uri = unique_uri()
      first_buffer = spawn(fn -> receive do: (:stop -> :ok) end)
      second_buffer = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(first_buffer, :stop)
        send(second_buffer, :stop)
      end)

      Client.did_open(client, uri, "elixir", first_buffer, snapshot("first", 9, 9))
      assert Client.validate_document_version(client, uri, 1, first_buffer, 9, 9) == :ok

      Client.did_close(client, uri)
      Client.did_open(client, uri, "elixir", second_buffer, snapshot("second", 3, 3))

      assert Client.validate_document_version(client, uri, 1, second_buffer, 3, 3) == :ok

      assert Client.validate_document_version(client, uri, 1, first_buffer, 9, 9) ==
               {:error, :version_mismatch}
    end

    test "reopening a document for its open buffer reconciles without a second didOpen", %{
      client: client
    } do
      uri = unique_uri()
      buffer = self()

      Client.did_open(client, uri, "elixir", buffer, snapshot("first", 3, 3))
      Client.did_open(client, uri, "elixir", buffer, snapshot("first", 3, 3))
      Client.did_open(client, uri, "elixir", buffer, snapshot("second", 5, 5))
      Client.did_open(client, uri, "elixir", buffer, snapshot("stale", 4, 4))

      assert Client.validate_document_version(client, uri, 2, buffer, 5, 5) == :ok
      transcript = transcript(client)

      assert document_events(transcript, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]

      assert transcript["documents"][uri]["text"] == "second"
    end

    test "opening a document for another buffer closes the previous document first", %{
      client: client
    } do
      uri = unique_uri()
      first_buffer = spawn(fn -> receive do: (:stop -> :ok) end)
      second_buffer = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(first_buffer, :stop)
        send(second_buffer, :stop)
      end)

      Client.did_open(client, uri, "elixir", first_buffer, snapshot("first", 9, 9))
      Client.did_open(client, uri, "elixir", second_buffer, snapshot("second", 3, 3))

      assert Client.validate_document_version(client, uri, 1, second_buffer, 3, 3) == :ok
      transcript = transcript(client)

      assert document_events(transcript, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didClose", nil},
               {"textDocument/didOpen", 1}
             ]

      assert transcript["documents"][uri]["text"] == "second"
    end
  end

  describe "client exit" do
    @tag :capture_log
    @tag custom_client: true
    test "a framing-limit exit fails every pending caller", %{diag_server: diag_server} do
      root = Minga.Test.TempDir.create!()
      root_uri = "file://#{root}"

      client =
        start_supervised!(
          Supervisor.child_spec(
            {Client,
             server_config: MockLSPServer.server_config(),
             root_path: root,
             diagnostics: diag_server},
            id: :framing_lsp_client,
            restart: :temporary
          )
        )

      if Client.status(client) != :ready do
        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{status: :ready, uri: ^root_uri}}
      end

      stalled_ref = Client.request(client, "mock/stall", %{})
      monitor = Process.monitor(client)
      trigger_ref = Client.request(client, "mock/oversized_frame", %{})
      reason = {:framing_error, {:body_too_large, 60_000_000}}

      assert_receive {:DOWN, ^monitor, :process, ^client, ^reason}
      assert_receive {:lsp_response, ^stalled_ref, {:error, {:client_exited, ^reason}}}
      assert_receive {:lsp_response, ^trigger_ref, {:error, {:client_exited, ^reason}}}
    end
  end

  describe "server requests" do
    @tag request_configuration: true,
         request_unknown: true,
         show_message_request: true,
         server_settings: %{"mock_lsp" => %{"nested" => %{"enabled" => true}, "value" => 1}}
    test "replies to configuration, unknown, and show-message requests after initialization", %{
      diag_server: diag_server
    } do
      # The mock echoes each response back as a diagnostic, so we inspect real wire replies.
      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/configuration-test.ex"
                      }}

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/configuration-test.ex")

      assert JSON.decode!(diag.message) == [
               %{"enabled" => true},
               %{},
               %{"mock_lsp" => %{"nested" => %{"enabled" => true}, "value" => 1}}
             ]

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/unknown-request-test.ex"
                      }}

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/unknown-request-test.ex")

      assert diag.code == "UNKNOWN"
      assert diag.message == "-32601:Method not found: mock/unknown"

      assert_receive {:minga_event, :diagnostics_updated,
                      %Minga.Events.DiagnosticsUpdatedEvent{
                        uri: "file:///tmp/show-message-request-test.ex"
                      }}

      [diag] = Diagnostics.for_uri(diag_server, "file:///tmp/show-message-request-test.ex")
      assert diag.code == "SHOWMSG"
      assert diag.message == "nil"
    end
  end

  describe "window/showMessage" do
    test "routes the message to the :log_message pipeline with severity prefix", %{client: client} do
      Minga.Events.subscribe(:log_message)

      assert {:ok, nil} =
               Client.request_sync(client, "mock/notices", %{
                 "notices" => [
                   %{
                     "method" => "window/showMessage",
                     "params" => %{"type" => 1, "message" => "mock show message"}
                   }
                 ]
               })

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{text: text, level: :error, subsystem: :lsp}}

      assert String.ends_with?(text, "[LSP/error] mock_lsp: mock show message")
    end
  end

  describe "shutdown handshake" do
    @tag custom_client: true
    test "strict shutdown exits cleanly and publishes stopped without a crash event", %{
      diag_server: diag_server
    } do
      root_path = Path.join(Minga.Test.TempDir.create!(), "LSP root %")
      File.mkdir!(root_path)
      uri = SyncServer.path_to_uri(root_path)
      marker = Path.join(root_path, "exited")

      client =
        start_supervised!(
          {Client,
           server_config: MockLSPServer.server_config(exit_marker: marker),
           root_path: root_path,
           diagnostics: diag_server},
          restart: :temporary
        )

      wait_until_ready(client)
      :ok = Client.shutdown(client)

      # The server writes this only when it accepts both messages; otherwise the client kills it.
      assert File.read(marker) == {:ok, "exited"}

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{name: :mock_lsp, uri: ^uri, status: :stopped}}

      # shutdown/1 returns after the client has terminated and sent its final status.
      refute_received {:minga_event, :lsp_status_changed,
                       %Minga.Events.LspStatusEvent{name: :mock_lsp, uri: ^uri, status: :crashed}}
    end
  end

  describe "async request/response" do
    setup do
      Minga.Events.subscribe(:diagnostics_updated)
      :ok
    end

    test "request refs stay distinct when cancellation precedes submission or follows completion",
         %{
           client: client,
           diag_server: diag_server
         } do
      for cancel_before_submission? <- [false, true] do
        canceled = Client.request(client, "mock/stall", %{})

        %{"id" => canceled_id} = latest_stalled_request(client)

        if cancel_before_submission?, do: assert(:ok = Client.cancel_request(client, canceled))

        completed = Client.request(client, "mock/stall", %{})
        assert canceled != completed

        %{"id" => completed_id} = latest_stalled_request(client)

        assert {:ok, nil} =
                 Client.request_sync(client, "mock/finish", %{"requestId" => completed_id})

        assert_receive {:lsp_response, ^completed, {:ok, "finished"}}

        unless cancel_before_submission?,
          do: assert(:ok = Client.cancel_request(client, canceled))

        assert_cancel_diagnostic(diag_server, canceled_id)

        canceled_request = %{"method" => "mock/stall", "id" => canceled_id}
        completed_request = %{"method" => "mock/stall", "id" => completed_id}
        cancel_notification = %{"method" => "$/cancelRequest", "id" => canceled_id}

        expected =
          if cancel_before_submission?,
            do: [canceled_request, cancel_notification, completed_request],
            else: [canceled_request, completed_request, cancel_notification]

        assert recent_events(client, 3) == expected
        refute_received {:lsp_response, ^canceled, _result}
      end

      assert Client.status(client) == :ready
    end

    test "an async caller exit cancels only its request", %{
      client: client,
      diag_server: diag_server
    } do
      parent = self()

      # Start the surviving request first so an abandoned request timing out cannot satisfy the test.
      completed_ref = Client.request(client, "mock/stall", %{})
      %{"id" => completed_id} = latest_stalled_request(client)

      {caller, monitor} =
        spawn_monitor(fn ->
          owner = Process.monitor(parent)
          Client.request(client, "mock/stall", %{})
          %{"id" => id} = latest_stalled_request(client)
          send(parent, {:stalled_wire_request, self(), id})

          receive do
            {:DOWN, ^owner, :process, ^parent, _reason} -> :ok
          end
        end)

      assert_receive {:stalled_wire_request, ^caller, abandoned_id}
      assert completed_id != abandoned_id

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      assert_cancel_diagnostic(diag_server, abandoned_id)

      assert {:ok, nil} =
               Client.request_sync(client, "mock/finish", %{"requestId" => completed_id})

      assert_receive {:lsp_response, ^completed_ref, {:ok, "finished"}}

      assert recent_events(client, 3) == [
               %{"method" => "mock/stall", "id" => completed_id},
               %{"method" => "mock/stall", "id" => abandoned_id},
               %{"method" => "$/cancelRequest", "id" => abandoned_id}
             ]
    end

    test "a timed-out request is canceled once and ignores its late response", %{
      client: client,
      diag_server: diag_server
    } do
      ref = Client.request(client, "mock/stall", %{})
      %{"id" => id} = stalled = latest_stalled_request(client)

      send(client, {:request_timeout, id})
      assert_receive {:lsp_response, ^ref, {:error, :timeout}}
      assert_cancel_diagnostic(diag_server, id)

      send(client, {:request_timeout, id})

      # The mock tries the late reply before answering the transcript request.
      assert recent_events(client, 2) == [
               stalled,
               %{"method" => "$/cancelRequest", "id" => id}
             ]

      refute_received {:lsp_response, ^ref, _result}
    end
  end

  defp assert_cancel_diagnostic(diag_server, id) do
    assert_receive {:minga_event, :diagnostics_updated,
                    %Minga.Events.DiagnosticsUpdatedEvent{
                      uri: "file:///tmp/cancel-request-test.ex"
                    }}

    message = inspect(id)

    assert [%{code: "CANCEL", message: ^message}] =
             Diagnostics.for_uri(diag_server, "file:///tmp/cancel-request-test.ex")
  end

  defp snapshot(content, version, sequence),
    do: %TextSnapshot{content: content, version: version, sequence: sequence}

  defp transcript(client) do
    ref = Client.request(client, "mock/transcript", %{})
    assert_receive {:lsp_response, ^ref, {:ok, transcript}}
    transcript
  end

  defp document_events(transcript, uri) do
    for %{"uri" => ^uri} = event <- transcript["events"],
        do: {event["method"], event["version"]}
  end

  defp latest_stalled_request(client) do
    assert [%{"method" => "mock/stall", "id" => _id} = event] = recent_events(client, 1)
    event
  end

  defp recent_events(client, limit) do
    assert {:ok, events} = Client.request_sync(client, "mock/recentEvents", %{"limit" => limit})
    events
  end

  defp wait_until_ready(client) do
    case Client.status(client) do
      :ready ->
        :ok

      _ ->
        {name, root} = Client.server_key(client)
        uri = SyncServer.path_to_uri(root)

        assert_receive {:minga_event, :lsp_status_changed,
                        %Minga.Events.LspStatusEvent{name: ^name, uri: ^uri, status: :ready}}
    end
  end

  defp unique_uri, do: "file:///tmp/test-#{System.unique_integer([:positive])}.ex"

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
