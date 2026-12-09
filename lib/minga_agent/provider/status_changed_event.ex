defmodule MingaAgent.Provider.StatusChangedEvent do
  @moduledoc """
  Payload for `:agent_provider_status_changed` events: a registered agent provider's availability changed, or its owning source unregistered it.
  """

  alias MingaAgent.Provider.Status

  @enforce_keys [:provider_id, :display_name, :status]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          provider_id: String.t(),
          display_name: String.t(),
          status: Status.t()
        }
end
