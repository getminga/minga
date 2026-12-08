defmodule MingaAgent.ToolApproval.Public do
  @moduledoc """
  Complete immutable approval data for editor and remote presentation.

  The target is the only approval identity. This value never contains the blocked worker's private reply PID.
  """

  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Target

  @derive JSON.Encoder
  @enforce_keys [:target, :name, :args, :preview]
  defstruct [:target, :name, :args, :preview, offer: %Offer{}]

  @type t :: %__MODULE__{
          target: Target.t(),
          name: String.t(),
          args: map(),
          preview: Preview.t(),
          offer: Offer.t()
        }

  @doc """
  Creates an editor-safe approval from its complete identity, preview and offer.

  The offer is what the card shows: its decisions with their keys and words, what the call needs and the rule a trust decision grants. It defaults to the standard four decisions.
  """
  @spec new(Target.t(), String.t(), map(), Preview.t(), Offer.t()) :: t()
  def new(%Target{} = target, name, args, %Preview{} = preview, offer \\ Offer.standard())
      when is_binary(name) and is_map(args) do
    %__MODULE__{target: target, name: name, args: args, preview: preview, offer: offer}
  end
end
