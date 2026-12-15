defmodule Minga.Test.WorkspaceLsp do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.LSP.Client.{Metadata, OpenDocument}
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer

  @spec attach(pid(), Minga.LSP.PositionEncoding.encoding() | :initializing) :: :ok
  def attach(buffer, encoding \\ :utf16) do
    parent = self()

    client =
      start_supervised!(
        {Task,
         fn ->
           if encoding != :initializing, do: Metadata.publish(%{}, encoding)
           send(parent, {:workspace_lsp_client_started, self()})
           client_loop(parent, %{}, encoding)
         end}
      )

    receive do
      {:workspace_lsp_client_started, ^client} -> :ok
    after
      Application.fetch_env!(:ex_unit, :assert_receive_timeout) ->
        raise "workspace LSP fixture did not start"
    end

    SyncServer.put_clients(buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(buffer) end)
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

  defp client_loop(parent, documents, encoding) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        client_loop(parent, documents, encoding)

      {:"$gen_call", from, :ready_encoding} ->
        reply =
          if encoding == :initializing, do: {:error, :client_not_ready}, else: {:ok, encoding}

        GenServer.reply(from, reply)
        client_loop(parent, documents, encoding)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        client_loop(parent, documents, encoding)

      {:"$gen_cast",
       {:request_document_async, uri, buffer, snapshot, method, params, caller, ref}} ->
        document = OpenDocument.open(uri, buffer, snapshot)
        documents = Map.put(documents, uri, document)
        Minga.LSP.Client.Metadata.publish_open_documents(documents)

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

        send(caller, {:lsp_document_admitted, ref, context})

        if method == "textDocument/prepareRename" do
          send(parent, {:workspace_lsp_async_request, method, params, caller, ref})
        else
          send(parent, {:workspace_lsp_request, method, params, ref})
        end

        client_loop(parent, documents, encoding)

      {:"$gen_call", from, {:request_document, uri, buffer, snapshot, method, params, _, ref}} ->
        document = OpenDocument.open(uri, buffer, snapshot)
        documents = Map.put(documents, uri, document)
        Minga.LSP.Client.Metadata.publish_open_documents(documents)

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

        send(parent, {:workspace_lsp_request, method, params, ref})
        GenServer.reply(from, {:ok, ref, context})
        client_loop(parent, documents, encoding)

      {:"$gen_call", from, {:validate_document_version, uri, version, buffer, revision, sequence}} ->
        result =
          OpenDocument.validate(Map.fetch!(documents, uri), version, buffer, revision, sequence)

        GenServer.reply(from, result)
        client_loop(parent, documents, encoding)

      {:"$gen_cast", {:async_request, method, params, _caller, ref}} ->
        send(parent, {:workspace_lsp_request, method, params, ref})
        client_loop(parent, documents, encoding)

      _message ->
        client_loop(parent, documents, encoding)
    end
  end
end
