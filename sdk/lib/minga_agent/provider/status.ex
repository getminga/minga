defmodule MingaAgent.Provider.Status do
  @moduledoc """
  Last known readiness of one registered agent provider.

  This is a compile-time stub.
  """

  @enforce_keys [:availability]
  defstruct availability: :unknown

  @typedoc "Provider-reported readiness."
  @type availability ::
          :unknown
          | {:ready, label :: String.t()}
          | {:unavailable, reason :: atom(), remedy :: String.t()}

  @type t :: %__MODULE__{availability: availability()}
end
