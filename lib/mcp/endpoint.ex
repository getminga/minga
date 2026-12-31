defmodule Minga.MCP.Endpoint do
  @moduledoc "The launch details for one MCP connection, after the caller has selected an allowed server."

  @derive {Inspect, only: [:name]}
  @enforce_keys [:name, :command]
  defstruct [:name, :command, :cwd, args: [], env: %{}]

  @type t :: %__MODULE__{
          name: String.t(),
          command: String.t(),
          args: [String.t()],
          env: %{String.t() => String.t()},
          cwd: String.t() | nil
        }
end
