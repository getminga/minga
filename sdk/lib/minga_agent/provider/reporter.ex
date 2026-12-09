defmodule MingaAgent.Provider.Reporter do
  @moduledoc """
  Capability returned by `Minga.Extension.Providers.register/2` to report one provider's status from any process.

  This is a compile-time stub.
  """

  @derive {Inspect, only: [:provider_id]}
  @enforce_keys [:provider_id, :token]
  defstruct @enforce_keys

  @opaque token :: reference()
  @type t :: %__MODULE__{provider_id: String.t(), token: token()}
end
