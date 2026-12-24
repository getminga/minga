defmodule MingaEditor.Agent.FolderRecovery do
  @moduledoc """
  Compatibility payload struct for the retired `agent_folder_recovery` (`0x7F`) wire opcode.

  Folder recovery (`New agent in folder…`) is retired: new chats outside a project start in an isolated scratch workspace and move in place with `SPC m p` (`:agent_move_to_project`), while restored read-only chats keep their folder refusal without offering to start a replacement chat. This struct remains only so the frozen `0x7F` GUI action still decodes cleanly and is ignored by `MingaEditor.Handlers.GuiActionHandler`.
  """

  @enforce_keys [:offer, :message_id]
  defstruct [:offer, :message_id]

  @type t :: %__MODULE__{offer: <<_::128>>, message_id: pos_integer()}

  @doc "Decodes the identity of one displayed recovery action."
  @spec new(<<_::128>>, pos_integer()) :: t()
  def new(offer, message_id), do: %__MODULE__{offer: offer, message_id: message_id}
end
