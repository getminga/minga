defmodule Minga.LSP.Client.Metadata do
  @moduledoc "Negotiated metadata for input handlers that cannot wait on an LSP client mailbox."

  alias Minga.LSP.PositionEncoding

  @enforce_keys [:encoding]
  defstruct [
    :encoding,
    completion_triggers: [],
    signature_triggers: [],
    selection_range?: false,
    document_highlight?: false
  ]

  @type t :: %__MODULE__{
          encoding: PositionEncoding.encoding(),
          completion_triggers: [String.t()],
          signature_triggers: [String.t()],
          selection_range?: boolean(),
          document_highlight?: boolean()
        }

  @doc "Starts the shared registry. Supervise it before starting any LSP clients."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_opts), do: Registry.child_spec(keys: :unique, name: __MODULE__)

  @doc "Publishes the calling client's negotiation facts for its process lifetime."
  @spec publish(map(), PositionEncoding.encoding()) :: :ok
  def publish(capabilities, encoding) do
    metadata = %__MODULE__{
      encoding: encoding,
      completion_triggers: triggers(capabilities, "completionProvider"),
      signature_triggers: triggers(capabilities, "signatureHelpProvider"),
      selection_range?: provider?(Map.get(capabilities, "selectionRangeProvider")),
      document_highlight?: provider?(Map.get(capabilities, "documentHighlightProvider"))
    }

    {:ok, _owner} = Registry.register(__MODULE__, self(), metadata)
    :ok
  end

  @doc "Reads negotiated metadata without calling the client, or returns nil before it is ready."
  @spec get(pid()) :: t() | nil
  def get(client) when is_pid(client) do
    case Registry.lookup(__MODULE__, client) do
      [{^client, metadata}] -> metadata
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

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
