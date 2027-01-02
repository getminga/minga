defmodule Minga.Frontend.Adapter.GUI.SidebarLayoutEncoder do
  @moduledoc "Encodes the shell's layout identity independently of visible rails."

  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}

  @spec encode({pos_integer(), pos_integer()}) :: binary()
  def encode({token, epoch}) do
    fields = %{window_token: token, layout_epoch: epoch}
    payload = Encode.encode_gui_sidebar_layout_context(fields)

    :gui_sidebar_layout_context
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_sidebar_layout_context())
    |> Writer.payload16(:payload, payload)
    |> Writer.finish()
  end
end
