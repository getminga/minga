defmodule Minga.LSP.ClientDocumentSyncedTest do
  @moduledoc """
  A subscriber learns of every text a language server receives for a buffer, and a semantic token request reaches the server only for the text it holds (#4483). A stale request would color the wrong characters.

  These tests run the real `Minga.LSP.Client` against `MockLSPServer` and read the server's transcript.
  """

  # async: false because MockLSPServer spawns OS processes that can race under heavy parallel load.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  alias Minga.Buffer.TextSnapshot
  alias Minga.Diagnostics
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.MockLSPServer
  alias Minga.Test.TempDir

  @legend {["variable"], []}

  setup_all do
    workspace = TempDir.create!()
    events = start_events()
    client = start_client(events, [semantic_tokens: true], root: workspace)
    await_ready()
    %{shared_client: client, shared_events: events, workspace: workspace}
  end

  setup context do
    path = Path.join(context.workspace, "document-#{System.unique_integer([:positive])}.ex")
    uri = SyncServer.path_to_uri(path)

    case context do
      %{custom_client: true} ->
        %{events: start_events(), uri: uri}

      %{semantic_tokens: false} ->
        events = start_events()
        client = start_client(events, [semantic_tokens: false], root: context.workspace)
        await_ready()
        %{client: client, uri: uri}

      %{shared_client: client, shared_events: events} ->
        Events.subscribe(:lsp_document_synced, events)
        on_exit(fn -> close_document(client, uri) end)
        %{client: client, uri: uri}
    end
  end

  describe "the synced document signal" do
    test "every notification that advances the server's text publishes one event naming that text",
         %{
           client: client,
           uri: uri
         } do
      buffer = self()

      Client.did_open(client, uri, "elixir", buffer, snapshot("one\n", 7, 3))
      assert_synced(client, uri, 3, 1, 7)

      Client.did_change(client, uri, buffer, snapshot("two\n", 8, 4))
      assert_synced(client, uri, 4, 2, 8)

      Client.did_change_incremental(client, uri, [{5, {0, 0, 0, 0, "x"}}], buffer, 9)
      assert_synced(client, uri, 5, 3, 9)

      # A request that finds the server behind sends the text first, and that send is published too.
      params = %{
        "textDocument" => %{"uri" => uri},
        "position" => %{"line" => 0, "character" => 0}
      }

      assert {:ok, ref, _context} =
               Client.request_document(
                 client,
                 uri,
                 buffer,
                 snapshot("three\n", 10, 6),
                 "textDocument/hover",
                 params
               )

      assert_synced(client, uri, 6, 4, 10)
      assert_receive {:lsp_response, ^ref, {:ok, nil}}

      # Text the server already holds is not sent, and nothing is published for it.
      Client.did_change(client, uri, buffer, snapshot("two\n", 8, 4))
      Client.did_change_incremental(client, uri, [{5, {0, 0, 0, 0, "x"}}], buffer, 9)

      # A document opened without a buffer has no change sequence to name.
      unbound = uri <> ".unbound"
      on_exit(fn -> close_document(client, unbound) end)
      Client.did_open(client, unbound, "elixir", "unbound\n")
      Client.did_change(client, unbound, "changed\n")

      Call.state(client)
      refute_received {:minga_event, :lsp_document_synced, _event}

      assert document_events(client, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2},
               {"textDocument/didChange", 3},
               {"textDocument/didChange", 4}
             ]
    end

    @tag custom_client: true
    test "an open queued before the server is ready is published once, when the client flushes it",
         %{
           events: events,
           uri: uri,
           workspace: root
         } do
      gate = Path.join(root, "initialize")

      client =
        start_client(events, [semantic_tokens: true, initialize: {:gate, gate}], root: root)

      Client.did_open(client, uri, "elixir", self(), snapshot("one\n", 7, 3))

      # The status call is answered after the open was handled, and the client was not ready for it.
      refute Client.status(client) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}

      File.touch!(gate)
      await_ready()
      assert_synced(client, uri, 3, 1, 7)
      assert Client.status(client) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}
    end

    test "announcing a buffer's document publishes it once more, with the text the server holds, and sends nothing",
         %{client: client, uri: uri} do
      buffer = self()
      Client.did_open(client, uri, "elixir", buffer, snapshot("one\n", 7, 3))
      Client.did_change(client, uri, buffer, snapshot("two\n", 8, 4))
      assert_synced(client, uri, 3, 1, 7)
      assert_synced(client, uri, 4, 2, 8)

      Client.announce_document(client, buffer)
      assert_synced(client, uri, 4, 2, 8)

      # A buffer the server holds no document for is announced by nothing.
      Client.announce_document(client, spawn(fn -> :ok end))
      Call.state(client)
      refute_received {:minga_event, :lsp_document_synced, _event}

      assert document_events(client, uri) == [
               {"textDocument/didOpen", 1},
               {"textDocument/didChange", 2}
             ]
    end

    @tag semantic_tokens: false
    test "a server without semantic tokens publishes no legend", %{client: client, uri: uri} do
      Client.did_open(client, uri, "elixir", self(), snapshot("one\n", 7, 3))

      assert_receive {:minga_event, :lsp_document_synced,
                      %DocumentSyncedEvent{semantic_token_legend: nil, context: context}}

      ref = Client.request_semantic_tokens(context)
      assert_receive {:lsp_response, ^ref, {:error, :unsupported}}
    end
  end

  describe "requesting semantic tokens for a synced document" do
    test "only current document contexts send a request and get tokens for the exact text",
         %{
           client: client,
           uri: uri
         } do
      previous_requests = semantic_requests(client)
      Client.did_open(client, uri, "elixir", self(), snapshot("one\n\ntwo\n", 7, 3))
      first = assert_synced(client, uri, 3, 1, 7)
      ref = Client.request_semantic_tokens(first)

      assert_receive {:lsp_response, ^ref, {:ok, %{"data" => [0, 0, 1, 0, 0, 2, 0, 1, 0, 0]}}}

      assert semantic_requests(client) == previous_requests ++ [{uri, 1}]

      Client.did_change(client, uri, self(), snapshot("one\ntwo\n", 7, 4))
      second = assert_synced(client, uri, 4, 2, 7)

      # The same buffer version names both texts; the change sequence tells them apart.
      stale = Client.request_semantic_tokens(first)
      assert_receive {:lsp_response, ^stale, {:error, :stale_document}}

      # Another buffer, and a document the server never opened, are not held either.
      other = Client.request_semantic_tokens(%{second | buffer: spawn(fn -> :ok end)})
      assert_receive {:lsp_response, ^other, {:error, :stale_document}}

      unknown = Client.request_semantic_tokens(%{second | uri: uri <> ".never-opened"})
      assert_receive {:lsp_response, ^unknown, {:error, :stale_document}}

      assert semantic_requests(client) == previous_requests ++ [{uri, 1}]

      current = Client.request_semantic_tokens(second)

      assert_receive {:lsp_response, ^current, {:ok, %{"data" => [0, 0, 1, 0, 0, 1, 0, 1, 0, 0]}}}

      assert semantic_requests(client) == previous_requests ++ [{uri, 1}, {uri, 2}]
    end

    @tag custom_client: true
    test "a client that is not ready answers client_not_ready",
         %{events: events, uri: uri, workspace: root} do
      client = start_client(events, [semantic_tokens: true, initialize: :stall], root: root)

      # Before initialization it cannot announce a buffer's document either.
      Client.announce_document(client, self())
      refute Client.status(client) == :ready
      refute_received {:minga_event, :lsp_document_synced, _event}

      context = %DocumentContext{
        client: client,
        buffer: self(),
        uri: uri,
        buffer_revision: 7,
        buffer_sequence: 3,
        lsp_version: 1,
        encoding: :utf16
      }

      ref = Client.request_semantic_tokens(context)
      assert_receive {:lsp_response, ^ref, {:error, :client_not_ready}}
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────────

  defp start_events do
    events = :"client_synced_events_#{System.unique_integer([:positive])}"
    start_supervised!(Events.child_spec(name: events))
    Events.subscribe(:lsp_document_synced, events)
    Events.subscribe(:lsp_status_changed, events)
    events
  end

  defp start_client(events, server_opts, root: root) do
    diagnostics =
      start_supervised!(
        {Diagnostics, name: :"client_synced_diag_#{System.unique_integer([:positive])}"}
      )

    start_supervised!(
      {Client,
       server_config: MockLSPServer.server_config(server_opts),
       root_path: root,
       diagnostics: diagnostics,
       events_registry: events}
    )
  end

  defp close_document(client, uri) do
    Client.did_close(client, uri)
    Call.state(client)
  end

  defp assert_synced(client, uri, sequence, lsp_version, revision) do
    buffer = self()

    assert_receive {:minga_event, :lsp_document_synced,
                    %DocumentSyncedEvent{context: context, semantic_token_legend: legend}}

    assert %DocumentContext{
             client: ^client,
             buffer: ^buffer,
             uri: ^uri,
             buffer_sequence: ^sequence,
             lsp_version: ^lsp_version,
             buffer_revision: ^revision,
             encoding: :utf8
           } = context

    assert legend == @legend
    context
  end

  defp snapshot(content, version, sequence),
    do: %TextSnapshot{content: content, version: version, sequence: sequence}

  defp transcript(client, params) do
    ref = Client.request(client, "mock/transcript", params)
    assert_receive {:lsp_response, ^ref, {:ok, %{"events" => events}}}
    events
  end

  defp document_events(client, uri) do
    for %{"method" => "textDocument/did" <> _} = event <- transcript(client, %{"uri" => uri}),
        do: {event["method"], event["version"]}
  end

  # Keep every URI so a misrouted request cannot disappear from the negative wire checks.
  defp semantic_requests(client) do
    for %{"method" => "textDocument/semanticTokens/full"} = event <- transcript(client, %{}),
        do: {event["uri"], event["documentVersion"]}
  end

  defp await_ready do
    assert_receive {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}}
  end
end
