defmodule MingaEditor.CompletionDocumentSyncTest do
  # async: false because the fake LSP servers run as OS processes.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Editing.Completion
  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.MockLSPServer
  alias MingaEditor.Shell.Traditional.ModalWorkflow

  setup_all do
    workspace = Minga.Test.TempDir.create!()
    %{workspace: workspace, shared_client: start_client_process(workspace, [])}
  end

  setup %{workspace: workspace} do
    dir = Path.join(workspace, Integer.to_string(System.unique_integer([:positive])))
    File.mkdir!(dir)
    path = Path.join(dir, "completion.txt")
    File.write!(path, "😀")

    # EditorCase gives this buffer private events: normal didChange delivery is held
    # throughout. Only document admission can synchronize it with the fake servers.
    ctx = start_editor("😀", file_path: path)
    :erlang.trace(ctx.editor, true, [:receive])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)
    %{ctx: ctx, dir: dir, uri: SyncServer.path_to_uri(path)}
  end

  test "initial completion and only the incomplete provider see the new text before their requests",
       %{ctx: ctx, dir: dir, uri: uri, shared_client: complete} do
    incomplete = start_client(ctx, dir, uri)
    open_shared_document(ctx, complete, uri)
    SyncServer.put_clients(ctx.buffer, [incomplete, complete])

    send_keys_sync(ctx, "A.")
    assert buffer_content(ctx) == "😀."

    await_completion(incomplete, uri)
    await_completion(complete, uri)
    first_incomplete = assert_initial_wire(incomplete, "😀.", 3)
    first_complete = assert_initial_wire(complete, "😀.", 3, uri)
    reply_completion(ctx, incomplete, first_incomplete, true, ["alphaRemote"])
    reply_completion(ctx, complete, first_complete, false, ["alphaLocal", "zeroItem"])
    assert Enum.sort(labels(ctx)) == ["alphaLocal", "alphaRemote", "zeroItem"]

    send_keys_sync(ctx, "a")
    assert buffer_content(ctx) == "😀.a"
    assert Enum.sort(labels(ctx)) == ["alphaLocal", "alphaRemote"]

    await_completion(incomplete, uri)

    assert [
             _,
             _,
             _,
             %{"method" => "textDocument/didChange", "version" => version},
             %{
               "method" => "textDocument/completion",
               "id" => refreshed,
               "triggerKind" => 3,
               "documentText" => "😀.a",
               "documentVersion" => version,
               "position" => %{"line" => 0, "character" => 4}
             }
           ] = transcript(incomplete)

    # The complete provider's original results were filtered without another request.
    assert ^first_complete = assert_initial_wire(complete, "😀.", 3, uri)
    reply_completion(ctx, incomplete, refreshed, false, ["alphaRefreshed"])
    assert Enum.sort(labels(ctx)) == ["alphaLocal", "alphaRefreshed"]
  end

  test "a provider joins completion only after negotiating its position encoding",
       %{ctx: ctx, dir: dir, uri: uri, shared_client: ready} do
    open_shared_document(ctx, ready, uri)
    gate = Path.join(dir, "initialize")
    starting = start_client(ctx, dir, uri, initialize: {:gate, gate}, position_encoding: "utf-8")
    SyncServer.put_clients(ctx.buffer, [starting, ready])

    :ok = :sys.suspend(starting, Call.timeout())

    try do
      state = send_keys_sync(ctx, "A.")
      assert buffer_content(ctx) == "😀."

      # The unavailable provider cannot take primary ownership or leave queued work.
      session = ModalWorkflow.completion_trigger(state).session
      assert Map.keys(session.provider_requests) == [{:lsp_client, ready}]

      await_completion(ready, uri)
      first = assert_initial_wire(ready, "😀.", 3, uri)
      reply_completion(ctx, ready, first, false, ["readyProvider"])
      assert labels(ctx) == ["readyProvider"]
      File.touch!(gate)
    after
      :ok = :sys.resume(starting, Call.timeout())
    end

    await_ready()
    assert [%{"method" => "textDocument/didOpen"}] = transcript(starting)

    send_keys_sync(ctx, ".")
    await_completion(starting, uri)
    await_completion(ready, uri)
    assert_initial_wire(starting, "😀..", 6)

    assert [
             _open,
             _first_change,
             _first_completion,
             %{"method" => "textDocument/didChange", "version" => version},
             %{
               "method" => "textDocument/completion",
               "id" => second,
               "documentText" => "😀..",
               "documentVersion" => version,
               "position" => %{"line" => 0, "character" => 4}
             }
           ] = transcript(ready, uri)

    reply_completion(ctx, ready, second, false, ["readyAgain"])
  end

  test "typing overtakes blocked admission and an unanswered request without losing the newest menu",
       %{ctx: ctx, dir: dir, uri: uri} do
    client = start_client(ctx, dir, uri, report_cancellations: true)
    SyncServer.put_clients(ctx.buffer, [client])
    editor = ctx.editor

    :ok = :sys.suspend(SyncServer, Call.timeout())

    try do
      send_keys_sync(ctx, "A..")
      assert buffer_content(ctx) == "😀.."
    after
      :ok = :sys.resume(SyncServer, Call.timeout())
    end

    assert_receive {:trace, ^editor, :receive, {:lsp_response, _ref, {:error, :stale_document}}}
    await_completion(client, uri)
    superseded = assert_initial_wire(client, "😀..", 4)
    refute labels(ctx)

    # The server has seen the request but hasn't answered. Typing is still admitted.
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "😀..."

    await_completion(client, uri)
    assert_receive {:trace, ^client, :receive, {:"$gen_cast", {:cancel_request, _ref}}}
    events = transcript(client)

    assert %{"id" => newest} =
             Enum.find(
               events,
               &match?(%{"method" => "textDocument/completion", "documentText" => "😀..."}, &1)
             )

    assert Enum.any?(events, &match?(%{"method" => "$/cancelRequest", "id" => ^superseded}, &1))

    reply_completion(ctx, client, newest, false, ["fresh"])
    assert labels(ctx) == ["fresh"]

    # Send a real, valid response to the cancelled wire ID after the new menu is visible.
    send_completion_reply(client, superseded, false, ["late"])
    assert labels(ctx) == ["fresh"]
    send_key_sync(ctx, 9)
    assert buffer_content(ctx) == "😀...fresh"
  end

  test "typing proceeds with the Client suspended and its death settles the queued request",
       %{ctx: ctx, dir: dir, uri: uri} do
    client = start_client(ctx, dir, uri)
    SyncServer.put_clients(ctx.buffer, [client])
    editor = ctx.editor
    monitor = Process.monitor(client)
    :ok = :sys.suspend(SyncServer, Call.timeout())
    :ok = :sys.suspend(client, Call.timeout())

    try do
      state = send_keys_sync(ctx, "A.")
      assert buffer_content(ctx) == "😀."

      [{ref, worker}] = Map.to_list(ModalWorkflow.completion_trigger(state).attempts)
      :erlang.trace(worker, true, [:send])
      :ok = :sys.resume(SyncServer, Call.timeout())

      assert_receive {:trace, ^worker, :send,
                      {:"$gen_cast",
                       {:request_document_async, ^uri, _, _, "textDocument/completion", _,
                        ^worker, ^ref}}, ^client}

      Process.exit(client, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^client, :killed}

      assert_receive {:trace, ^editor, :receive,
                      {:lsp_response, ^ref, {:error, {:client_exited, :killed}}}}

      assert ModalWorkflow.completion_generation(editor_state(ctx)) == 0
    after
      :ok = :sys.resume(SyncServer, Call.timeout())
      Process.demonitor(monitor, [:flush])
    end
  end

  test "a current refusal retires its pending menu without writing a completion request",
       %{ctx: ctx, uri: uri, shared_client: client} do
    open_shared_document(ctx, client, uri)
    SyncServer.put_clients(ctx.buffer, [client])
    Client.did_close(client, uri)
    Call.state(client)

    send_keys_sync(ctx, "A.")
    editor = ctx.editor
    assert_receive {:trace, ^editor, :receive, {:lsp_response, _ref, {:error, :unknown_document}}}
    assert ModalWorkflow.completion_generation(editor_state(ctx)) == 0

    assert [%{"method" => "textDocument/didOpen"}, %{"method" => "textDocument/didClose"}] =
             transcript(client, uri)
  end

  defp start_client(ctx, dir, uri, opts \\ []) do
    client = start_client_process(dir, opts)
    open_document(ctx, client, uri)
    client
  end

  defp start_client_process(dir, opts) do
    events = :"completion_sync_lsp_#{System.unique_integer([:positive])}"
    start_supervised!(Events.child_spec(name: events), id: events)
    Events.subscribe(:lsp_status_changed, events)

    client =
      start_supervised!(
        {Client,
         root_path: dir,
         events_registry: events,
         server_config:
           MockLSPServer.server_config(
             Keyword.merge(
               [
                 controlled_completion: true,
                 position_encoding: "utf-16",
                 empty_diagnostics: true
               ],
               opts
             )
           )},
        id: make_ref(),
        restart: :temporary
      )

    unless Keyword.has_key?(opts, :initialize), do: await_ready()
    client
  end

  defp open_shared_document(ctx, client, uri) do
    on_exit(fn ->
      :erlang.trace(client, false, [:receive])
      Client.did_close(client, uri)
      Call.state(client)
    end)

    open_document(ctx, client, uri)
  end

  defp open_document(ctx, client, uri) do
    :erlang.trace(client, true, [:receive])
    Client.did_open(client, uri, "plaintext", ctx.buffer, Buffer.text_snapshot(ctx.buffer))
    Call.state(client)
  end

  defp await_ready do
    assert_receive {:minga_event, :lsp_status_changed, %Events.LspStatusEvent{status: :ready}}
  end

  defp assert_initial_wire(client, text, column, uri \\ nil) do
    assert [
             %{"method" => "textDocument/didOpen"},
             %{"method" => "textDocument/didChange", "version" => version},
             %{
               "method" => "textDocument/completion",
               "id" => id,
               "triggerKind" => 2,
               "documentText" => ^text,
               "documentVersion" => version,
               "position" => %{"line" => 0, "character" => ^column}
             }
           ] = transcript(client, uri)

    id
  end

  defp await_completion(client, uri) do
    assert_receive {:trace, ^client, :receive,
                    {:"$gen_cast",
                     {:request_document_async, ^uri, _, _, "textDocument/completion", _, _, _}}}
  end

  defp transcript(client, uri \\ nil) do
    ref = Client.request(client, "mock/transcript", %{"uri" => uri})
    assert_receive {:lsp_response, ^ref, {:ok, %{"events" => events}}}
    events
  end

  defp reply_completion(%{editor: editor}, client, id, incomplete, labels) do
    send_completion_reply(client, id, incomplete, labels)

    assert_receive {:trace, ^editor, :receive,
                    {:completion_processed, {_, _, _, ^client, _, _, _, _, _}, _batch}}
  end

  defp send_completion_reply(client, id, incomplete, labels) do
    ref =
      Client.request(client, "mock/replyCompletion", %{
        "id" => id,
        "result" => %{
          "isIncomplete" => incomplete,
          "items" => Enum.map(labels, &%{"label" => &1})
        }
      })

    assert_receive {:lsp_response, ^ref, {:ok, nil}}
  end

  defp labels(ctx) do
    case ModalWorkflow.completion(editor_state(ctx)) do
      %Completion{filtered: items} -> Enum.map(items, & &1.label)
      nil -> nil
    end
  end
end
