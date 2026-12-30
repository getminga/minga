defmodule MingaEditor.UI.Picker.GroupNotice do
  @moduledoc """
  A non-selectable status chip and instruction shown once under a picker group header when filtering leaves at least one matching item in that group.
  """

  alias MingaEditor.UI.Picker.Item.Status

  @enforce_keys [:group, :message]
  defstruct group: "", status: "", status_tone: :none, message: ""

  @type tone :: :none | Status.tone()

  @type t :: %__MODULE__{
          group: String.t(),
          status: String.t(),
          status_tone: tone(),
          message: String.t()
        }

  @doc "Builds a group notice with an optional `Item.Status` chip."
  @spec new(String.t(), Status.t() | nil, String.t()) :: t()
  def new(group, nil, message) when is_binary(group) and is_binary(message) do
    %__MODULE__{group: group, status: "", status_tone: :none, message: message}
  end

  def new(group, %Status{tone: tone, text: text}, message)
      when is_binary(group) and is_binary(message) do
    %__MODULE__{group: group, status: text, status_tone: tone, message: message}
  end
end
