defmodule Minga.Distribution.Events.NodeDisconnectedEvent do
  @moduledoc "Broadcast when a configured remote node disconnects."

  @enforce_keys [:server_name, :node, :reason, :disconnected_at]
  defstruct [:server_name, :node, :reason, :disconnected_at, :destination, :retry_revision]

  @type t :: %__MODULE__{
          server_name: String.t(),
          node: node(),
          reason: term(),
          retry_revision: reference() | nil,
          destination: Minga.Distribution.ConnectionManager.destination() | nil,
          disconnected_at: DateTime.t()
        }
end
