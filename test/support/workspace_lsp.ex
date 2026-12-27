defmodule Minga.Test.WorkspaceLsp do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.LSP.Client.{Metadata, OpenDocument}
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias MingaEditor.State.LSP, as: LSPState

  @spec start_private!(module(), atom(), atom()) :: :ok
  def start_private!(owner, server, table) do
    events = Module.concat(owner, LspEvents)
    buffers = Module.concat(owner, LspBuffers)
    supervisor = Module.concat(owner, LspClients)
    start_supervised!({Minga.Events, name: events})
    start_supervised!({Registry, keys: :unique, name: buffers})
    start_supervised!({Minga.LSP.Supervisor, name: supervisor})
    options = start_supervised!({Minga.Config.Options, name: nil, events_registry: events})

    start_supervised!(
      {SyncServer,
       name: server,
       table: table,
       events_registry: events,
       buffer_registry: buffers,
       lsp_supervisor: supervisor,
       options_server: options}
    )

    :ok
  end

  @spec bind_editor(pid(), GenServer.server(), atom()) :: :ok
  def bind_editor(editor, server, table) do
    Call.replace_state(editor, fn state ->
      %{state | lsp: LSPState.new(sync_server: server, sync_table: table)}
    end)

    :ok
  end

  @spec attach(atom(), pid(), Minga.LSP.PositionEncoding.encoding() | :initializing, map()) :: :ok
  def attach(sync_table, buffer, encoding, capabilities \\ %{}) do
    attach_client(sync_table, buffer, encoding, capabilities, :editor)
  end

  @doc "Reports each async document request with its worker pid so the test can reply through it."
  @spec attach_for_worker_replies(atom(), pid()) :: :ok
  def attach_for_worker_replies(sync_table, buffer) do
    attach_client(sync_table, buffer, :utf16, %{}, :worker)
  end

  defp attach_client(sync_table, buffer, encoding, capabilities, reply_via) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           if encoding != :initializing, do: Metadata.publish(capabilities, encoding)
           send(parent, {:workspace_lsp_client_started, self()})
           client_loop({parent, reply_via}, %{}, encoding)
         end}
      )

    receive do
      {:workspace_lsp_client_started, ^client} -> :ok
    after
      Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
        raise "workspace LSP fixture did not start"
    end

    SyncServer.put_clients(buffer, [client], sync_table)
    on_exit(fn -> SyncServer.remove_buffer(buffer, sync_table) end)
  end

  # Enqueue these calls inside the buffer while it serves the command's first
  # observation, before its reply can trigger any follow-up read or admission.
  @spec queue_after_capture(pid(), [term()]) :: :ok
  def queue_after_capture(buffer, requests) do
    caller = self()
    requests = Enum.map(requests, &{make_ref(), &1})

    hook = fn
      :armed, {:in, {:"$gen_call", {^caller, _tag}, _observation}}, _state ->
        Enum.each(requests, fn {tag, request} ->
          send(self(), {:"$gen_call", {caller, tag}, request})
        end)

        :done

      status, _event, _state ->
        status
    end

    :sys.install(buffer, {:workspace_lsp_capture, hook, :armed})
  end

  @spec restore_after_capture(pid(), Buffer.Document.position()) :: :ok
  def restore_after_capture(buffer, cursor) do
    queue_after_capture(buffer, [
      {:insert_text, "x", EditSource.user()},
      :undo,
      {:move_to, cursor}
    ])
  end

  @spec publish_document(
          String.t(),
          pid(),
          Minga.Buffer.TextSnapshot.t(),
          Minga.LSP.PositionEncoding.encoding(),
          %{optional(String.t()) => OpenDocument.t()}
        ) :: {DocumentContext.t(), %{optional(String.t()) => OpenDocument.t()}}
  def publish_document(uri, buffer, snapshot, encoding, documents \\ %{}) do
    document = OpenDocument.open(uri, buffer, snapshot)
    documents = Map.put(documents, uri, document)
    Metadata.publish_open_documents(documents)

    context = %DocumentContext{
      client: self(),
      buffer: buffer,
      uri: uri,
      buffer_file_path: snapshot.file_path,
      buffer_revision: snapshot.version,
      buffer_sequence: snapshot.sequence,
      lsp_version: document.version,
      encoding: encoding,
      workspace_baselines: documents
    }

    {context, documents}
  end

  defp client_loop({parent, reply_via} = observer, documents, encoding) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        client_loop(observer, documents, encoding)

      {:"$gen_call", from, :ready_encoding} ->
        reply =
          if encoding == :initializing, do: {:error, :client_not_ready}, else: {:ok, encoding}

        GenServer.reply(from, reply)
        client_loop(observer, documents, encoding)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        client_loop(observer, documents, encoding)

      {:"$gen_cast",
       {:request_document_async, uri, buffer, snapshot, method, params, caller, ref}} ->
        {context, documents} = publish_document(uri, buffer, snapshot, encoding, documents)

        send(caller, {:lsp_document_admitted, ref, context})

        if reply_via == :worker or method == "textDocument/prepareRename" do
          send(parent, {:workspace_lsp_async_request, method, params, caller, ref})
        else
          send(parent, {:workspace_lsp_request, method, params, ref})
        end

        client_loop(observer, documents, encoding)

      {:"$gen_call", from, {:request_document, uri, buffer, snapshot, method, params, _, ref}} ->
        {context, documents} = publish_document(uri, buffer, snapshot, encoding, documents)

        send(parent, {:workspace_lsp_request, method, params, ref})
        GenServer.reply(from, {:ok, ref, context})
        client_loop(observer, documents, encoding)

      {:"$gen_call", from, {:validate_document_version, uri, version, buffer, revision, sequence}} ->
        result =
          OpenDocument.validate(Map.fetch!(documents, uri), version, buffer, revision, sequence)

        GenServer.reply(from, result)
        client_loop(observer, documents, encoding)

      {:"$gen_cast", {:async_request, method, params, _caller, ref}} ->
        send(parent, {:workspace_lsp_request, method, params, ref})
        client_loop(observer, documents, encoding)

      _message ->
        client_loop(observer, documents, encoding)
    end
  end
end
