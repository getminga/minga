defmodule MingaEditor.Commands.VisualCutTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Hammox

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Test.ClipboardFixture
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  for keys <- ["vld", "vlx", "Vd", "Vx"] do
    test "refused #{keys} keeps the register and clipboard available for paste" do
      clipboard = ClipboardFixture.start!()
      store = start_supervised!({Agent, fn -> nil end})
      stub(Minga.Clipboard.Mock, :write, fn text -> Agent.update(store, fn _ -> text end) end)
      stub(Minga.Clipboard.Mock, :read, fn -> Agent.get(store, & &1) end)
      ctx = start_editor("keep\nαβγ", clipboard: :unnamedplus, clipboard_server: clipboard)
      send_keys_sync(ctx, "yyj")
      :ok = Buffer.set_read_only(ctx.buffer, true)
      revision = Buffer.sync_revision(ctx.buffer)

      send_keys_sync(ctx, unquote(keys))

      assert buffer_content(ctx) == "keep\nαβγ"
      assert Buffer.sync_revision(ctx.buffer) == revision
      assert register(ctx) == {"keep\n", :linewise}
      assert Clipboard.read(clipboard) == "keep\n"
      assert notice_message(ctx) == "Buffer is read-only"
      :ok = Buffer.set_read_only(ctx.buffer, false)
      send_keys_sync(ctx, "p")
      assert buffer_content(ctx) == "keep\nαβγ\nkeep"
    end
  end

  test "deleting a Visual suffix leaves the next Normal edit on the surviving grapheme" do
    ctx = start_editor("猫ab\r\nnext")
    send_keys_sync(ctx, "lvld")
    assert buffer_content(ctx) == "猫\r\nnext"
    assert register(ctx) == {"ab", :charwise}
    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "\r\nnext"
  end

  test "changing a reversed Visual suffix inserts after the surviving grapheme" do
    ctx = start_editor("猫ab\r\nnext")
    send_keys_sync(ctx, "$vhc!<Esc>")
    assert buffer_content(ctx) == "猫!\r\nnext"
    assert register(ctx) == {"ab", :charwise}
  end

  defp register(ctx), do: ctx |> editor_state() |> Editing.registers() |> Registers.get("")
end
