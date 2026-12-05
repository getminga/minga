defmodule MingaEditor.Integration.NormalReplaceAdviceTest do
  # Editor command advice is registered in the shared config advice table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice

  test "the buffer owner refuses a replacement made read-only inside advice" do
    ctx = start_editor("seed\nabcdef")
    send_keys_sync(ctx, "i!<Esc>j0")
    on_exit(fn -> Advice.reset() end)

    :ok =
      Advice.register(:before, :replace_char, fn state ->
        :ok = Buffer.set_read_only(ctx.buffer, true)
        state
      end)

    send_keys_sync(ctx, "3rx")
    assert buffer_content(ctx) == "!seed\nabcdef"
    assert editor_mode(ctx) == :normal
    assert notice_message(ctx) == "Buffer is read-only"

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "!seed\n!abcdef"
  end
end
