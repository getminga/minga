defmodule Minga.Frontend.Adapter.GUI.SidebarLayoutEncoderTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Frontend.Manager.PendingFrame
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.SidebarCapacity

  test "the len16 sidebar context leaves the following commit at its command boundary" do
    token = 0x100000001
    epoch = 3
    begin_frame = Protocol.encode_begin_frame(1, 0, 1)
    commit = Protocol.encode_commit_frame(1, 0)
    binding = {:sidebar_layout, {token, epoch}, nil}
    commands = SidebarCapacity.attach([begin_frame, commit], binding)

    assert {:ok, frame} = PendingFrame.from_commands(commands, binding)
    assert frame.batch == begin_frame <> <<0xC5, 16::16, token::64, epoch::64>> <> commit
  end
end
