defmodule Minga.Distribution.Events.NodeDisconnectedEvent do
  @moduledoc "Broadcast when a configured remote node disconnects."

  @enforce_keys [:server_name, :node, :reason, :disconnected_at]
  defstruct [:server_name, :node, :reason, :disconnected_at, :retry_revision]

  @type t :: %__MODULE__{
          server_name: String.t(),
          node: node(),
          reason: term(),
          retry_revision: reference() | nil,
          disconnected_at: DateTime.t()
        }
end
