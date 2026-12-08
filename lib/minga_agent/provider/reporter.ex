defmodule MingaAgent.Provider.Reporter do
  @moduledoc """
  Capability to report status for one registered agent provider.

  Registration through `Minga.Extension.Providers.register/2` returns a reporter. Any process that holds it can report the provider's availability, so an extension can update readiness from its own long-lived process. The token is unforgeable and changes whenever the provider is registered again, so a reporter from an earlier registration or a removed provider is rejected.
  """

  @derive {Inspect, only: [:provider_id]}
  @enforce_keys [:provider_id, :token]
  defstruct @enforce_keys

  @opaque token :: reference()
  @type t :: %__MODULE__{provider_id: String.t(), token: token()}

  @doc "Issues a reporter for one registration of an agent provider."
  @spec issue(String.t()) :: t()
  def issue(provider_id) when is_binary(provider_id) and provider_id != "",
    do: %__MODULE__{provider_id: provider_id, token: make_ref()}
end
