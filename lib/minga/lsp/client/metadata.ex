defmodule Minga.LSP.Client.Metadata do
  @moduledoc "Negotiated metadata and lifecycle facts for callers that cannot wait on an LSP client mailbox."

  alias Minga.Events.LspStatusEvent
  alias Minga.LSP.Client.OpenDocument
  alias Minga.LSP.DocumentContext
  alias Minga.LSP.PositionEncoding

  defstruct encoding: nil,
            server_name: nil,
            root_path: nil,
            status: :starting,
            started_at: nil,
            capabilities: %{},
            completion_triggers: [],
            signature_triggers: [],
            selection_range?: false,
            document_highlight?: false,
            open_documents: nil

  @type t :: %__MODULE__{
          encoding: PositionEncoding.encoding() | nil,
          server_name: atom() | nil,
          root_path: String.t() | nil,
          status: LspStatusEvent.status(),
          started_at: integer() | nil,
          capabilities: map(),
          completion_triggers: [String.t()],
          signature_triggers: [String.t()],
          selection_range?: boolean(),
          document_highlight?: boolean(),
          open_documents: %{optional(String.t()) => OpenDocument.t()} | nil
        }

  @doc "Starts the shared registry. Supervise it before starting any LSP clients."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  @doc "Creates the idle-stop journal owned by the client supervisor, so it survives sync coordinator restarts."
  @spec start_idle_journal() :: :ok
  def start_idle_journal do
    table = :ets.new(:lsp_idle_stops, [:set, :public])
    {:ok, _} = Registry.register(__MODULE__, {:idle_stops, self()}, table)
    :ok
  end

  @doc "Returns the journal for the given live client supervisor."
  @spec idle_journal(pid()) :: :ets.tid()
  def idle_journal(supervisor) do
    [{^supervisor, table}] = Registry.lookup(__MODULE__, {:idle_stops, supervisor})
    table
  end

  @doc "Publishes the calling client's initial lifecycle facts before initialization completes."
  @spec publish_lifecycle(
          atom(),
          String.t(),
          LspStatusEvent.status(),
          integer()
        ) :: :ok
  def publish_lifecycle(server_name, root_path, status, started_at)
      when is_atom(server_name) and is_binary(root_path) and is_integer(started_at) do
    upsert(
      %__MODULE__{
        encoding: nil,
        server_name: server_name,
        root_path: root_path,
        status: status,
        started_at: started_at,
        open_documents: %{}
      },
      fn existing ->
        %{
          existing
          | server_name: server_name,
            root_path: root_path,
            status: status,
            started_at: started_at,
            open_documents: existing.open_documents || %{}
        }
      end
    )
  end

  @doc "Updates only the calling client's lifecycle status without blocking callers."
  @spec update_status(LspStatusEvent.status()) :: :ok
  def update_status(status) do
    case Registry.lookup(__MODULE__, self()) do
      [{_pid, %__MODULE__{} = existing}] ->
        _updated =
          Registry.update_value(__MODULE__, self(), fn _ -> %{existing | status: status} end)

        :ok

      [] ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Publishes the calling client's negotiation facts for its process lifetime."
  @spec publish(map(), PositionEncoding.encoding()) :: :ok
  def publish(capabilities, encoding) do
    completion_triggers = triggers(capabilities, "completionProvider")
    signature_triggers = triggers(capabilities, "signatureHelpProvider")
    selection_range? = provider?(Map.get(capabilities, "selectionRangeProvider"))
    document_highlight? = provider?(Map.get(capabilities, "documentHighlightProvider"))

    upsert(
      %__MODULE__{
        encoding: encoding,
        status: :ready,
        capabilities: capabilities,
        completion_triggers: completion_triggers,
        signature_triggers: signature_triggers,
        selection_range?: selection_range?,
        document_highlight?: document_highlight?,
        open_documents: %{}
      },
      fn existing ->
        %{
          existing
          | encoding: encoding,
            capabilities: capabilities,
            completion_triggers: completion_triggers,
            signature_triggers: signature_triggers,
            selection_range?: selection_range?,
            document_highlight?: document_highlight?,
            open_documents: existing.open_documents || %{}
        }
      end
    )
  end

  @doc "Publishes the calling client's open-document version table without calling its mailbox."
  @spec publish_open_documents(%{optional(String.t()) => OpenDocument.t()}) :: :ok
  def publish_open_documents(open_documents) when is_map(open_documents) do
    upsert(
      %__MODULE__{open_documents: open_documents},
      fn existing -> %{existing | open_documents: open_documents} end
    )
  end

  @doc "Validates a published document version without touching the client mailbox."
  @spec validate_document_version(
          GenServer.server(),
          String.t(),
          non_neg_integer(),
          pid(),
          non_neg_integer(),
          Minga.Buffer.ChangeLog.sequence()
        ) :: :ok | {:error, atom()}
  def validate_document_version(server, uri, wire_version, buffer, buffer_revision, sequence)
      when is_binary(uri) and is_integer(wire_version) and wire_version >= 0 and is_pid(buffer) and
             is_integer(buffer_revision) and buffer_revision >= 0 and is_integer(sequence) and
             sequence >= 0 do
    with pid when is_pid(pid) <- resolve_pid(server),
         %__MODULE__{open_documents: open_documents} when is_map(open_documents) <-
           lifecycle(pid) do
      case Map.fetch(open_documents, uri) do
        {:ok, doc} -> OpenDocument.validate(doc, wire_version, buffer, buffer_revision, sequence)
        :error -> {:error, :unknown_document}
      end
    else
      _unavailable -> {:error, :client_unavailable}
    end
  end

  @doc "Checks whether `context` still names the client's published snapshot without calling the client."
  @spec context_current?(DocumentContext.t()) :: boolean()
  def context_current?(%DocumentContext{} = context) do
    validate_document_version(
      context.client,
      context.uri,
      context.lsp_version,
      context.buffer,
      context.buffer_revision,
      context.buffer_sequence
    ) == :ok
  end

  @doc "Reads metadata after position encoding has been negotiated, or nil if unavailable or starting."
  @spec get(pid()) :: t() | nil
  def get(client) when is_pid(client) do
    if Process.alive?(client) do
      case lifecycle(client) do
        %__MODULE__{encoding: encoding} = metadata when encoding != nil -> metadata
        _unready_or_missing -> nil
      end
    end
  end

  @doc "Reads lifecycle metadata without calling the client, including while starting."
  @spec lifecycle(pid()) :: t() | nil
  def lifecycle(client) when is_pid(client) do
    case Registry.lookup(__MODULE__, client) do
      [{^client, metadata}] -> metadata
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "Returns `{server_name, root_path}` when the metadata carries both identity fields."
  @spec server_key(t()) :: {atom(), String.t()} | nil
  def server_key(%__MODULE__{server_name: name, root_path: root})
      when is_atom(name) and is_binary(root),
      do: {name, root}

  def server_key(_metadata), do: nil

  @spec upsert(t(), (t() -> t())) :: :ok
  defp upsert(default, update_fn) do
    case Registry.lookup(__MODULE__, self()) do
      [{_pid, %__MODULE__{} = existing}] ->
        _updated = Registry.update_value(__MODULE__, self(), fn _ -> update_fn.(existing) end)
        :ok

      [] ->
        {:ok, _owner} = Registry.register(__MODULE__, self(), default)
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @spec resolve_pid(GenServer.server()) :: pid() | nil
  defp resolve_pid(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid, else: nil)
  defp resolve_pid(name) when is_atom(name), do: Process.whereis(name)
  defp resolve_pid(_server), do: nil

  @spec provider?(term()) :: boolean()
  defp provider?(value), do: value == true or is_map(value)

  @spec triggers(map(), String.t()) :: [String.t()]
  defp triggers(capabilities, provider) do
    case capabilities do
      %{^provider => %{"triggerCharacters" => chars}} when is_list(chars) -> chars
      _ -> []
    end
  end
end
