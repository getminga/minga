defmodule Minga.Distribution.Events.NodeUpgradeRequiredEvent do
  @moduledoc "Broadcast when a configured remote node fails the RemoteAPI version compatibility check."

  @enforce_keys [:server_name, :node, :reason]
  defstruct [:server_name, :node, :reason]

  @type t :: %__MODULE__{
          server_name: String.t(),
          node: node(),
          reason: term()
        }
end
