defmodule Minga.Distribution.Events.NodeConnectedEvent do
  @moduledoc "Broadcast when a configured remote node connects."

  @enforce_keys [:server_name, :node, :connected_at]
  defstruct [:server_name, :node, :connected_at, :resumed, capabilities: nil]

  @type t :: %__MODULE__{
          server_name: String.t(),
          node: node(),
          connected_at: DateTime.t(),
          resumed: Minga.Distribution.ConnectionManager.destination() | nil,
          capabilities: map() | nil
        }
end
