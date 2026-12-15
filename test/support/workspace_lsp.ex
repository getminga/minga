defmodule Minga.Test.WorkspaceLsp do
  @moduledoc false

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.SyncServer

  @spec attach(pid()) :: :ok
  def attach(buffer) do
    parent = self()
    client = start_supervised!({Task, fn -> client_loop(parent, %{}) end})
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

  defp client_loop(parent, documents) do
    receive do
      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        client_loop(parent, documents)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        client_loop(parent, documents)

      {:"$gen_call", from, {:request_document, uri, buffer, snapshot, method, params, _, ref}} ->
        document = OpenDocument.open(uri, buffer, snapshot)
        documents = Map.put(documents, uri, document)

        context = %DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: document.version,
          encoding: :utf16,
          workspace_baselines: documents
        }

        send(parent, {:workspace_lsp_request, method, params, ref})
        GenServer.reply(from, {:ok, ref, context})
        client_loop(parent, documents)

      {:"$gen_call", from, {:validate_document_version, uri, version, buffer, revision, sequence}} ->
        result =
          OpenDocument.validate(Map.fetch!(documents, uri), version, buffer, revision, sequence)

        GenServer.reply(from, result)
        client_loop(parent, documents)

      {:"$gen_cast", {:async_request, method, params, _caller, ref}} ->
        send(parent, {:workspace_lsp_request, method, params, ref})
        client_loop(parent, documents)

      _message ->
        client_loop(parent, documents)
    end
  end
end
