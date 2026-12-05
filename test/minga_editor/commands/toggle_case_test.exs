defmodule MingaEditor.Commands.ToggleCaseTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  test "counts stop on the physical row and the next edit hits the visible character" do
    for {source, keys, expected, caret, after_delete} <- [
          {"aBc\r\nnext", "4~", "AbC\r\nnext", {0, 2}, "Ab\r\nnext"},
          {"abc\nnext", "3~", "ABC\nnext", {0, 2}, "AB\nnext"},
          {"aBc\r\nnext", "$~", "aBC\r\nnext", {0, 2}, "aB\r\nnext"},
          {"abcd", "l2~", "aBCd", {0, 3}, "aBC"},
          {"abc\n\r\nnext", String.duplicate("9", 30) <> "~", "ABC\n\r\nnext", {0, 2},
           "AB\n\r\nnext"}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == expected
      assert buffer_cursor(ctx) == caret

      send_keys_sync(ctx, "x")
      assert buffer_content(ctx) == after_delete
    end
  end

  test "case expansion and combining marks form one edit with an exact delta and undo" do
    source = "seed\ne\u0301ßİz\r\nnext"
    expected = "seed\nE\u0301SSi\u0307z\r\nnext"
    ctx = start_editor(source)
    send_keys_sync(ctx, "\"ayyj0")
    version = Buffer.version(ctx.buffer)

    send_keys_sync(ctx, "3~")
    assert buffer_content(ctx) == expected
    assert buffer_cursor(ctx) == {1, 8}
    assert Buffer.version(ctx.buffer) == version + 1
    assert {:ok, [delta]} = Buffer.consume_edit_deltas(ctx.buffer, :test)
    assert delta.inserted_text == "E\u0301SSi\u0307"
    assert delta.old_end_position == {1, 7}
    assert delta.new_end_position == {1, 8}
    assert register(ctx, "") == {"seed\n", :linewise}
    assert register(ctx, "a") == {"seed\n", :linewise}

    send_keys_sync(ctx, "0~u")
    assert buffer_content(ctx) == expected
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == source
  end

  test "at row end the caret rests on the last resulting grapheme even after case expands" do
    ctx = start_editor("xß\r\nnext")
    send_keys_sync(ctx, "$~")
    assert buffer_content(ctx) == "xSS\r\nnext"
    assert buffer_cursor(ctx) == {0, 2}
    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "xS\r\nnext"
  end

  test "dot repeats the requested count and a successful explicit dot count becomes the new count" do
    ctx = start_editor("ab\nwxyz\nmnop\nqrst")
    send_keys_sync(ctx, "9~j0.")
    assert buffer_content(ctx) == "AB\nWXYZ\nmnop\nqrst"
    assert buffer_cursor(ctx) == {1, 3}

    send_keys_sync(ctx, "j02.j0.")
    assert buffer_content(ctx) == "AB\nWXYZ\nMNop\nQRst"
    assert buffer_cursor(ctx) == {3, 2}
  end

  test "uncased characters advance the caret and are repeatable without writing or dirtying the buffer" do
    ctx = start_editor("!界?\nabc")
    version = Buffer.version(ctx.buffer)
    send_keys_sync(ctx, "2~")
    assert buffer_content(ctx) == "!界?\nabc"
    assert buffer_cursor(ctx) == {0, 4}
    assert Buffer.version(ctx.buffer) == version
    refute Buffer.dirty?(ctx.buffer)

    send_keys_sync(ctx, "j0.")
    assert buffer_content(ctx) == "!界?\nABc"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "!界?\nabc"
  end

  test "an empty row preserves line separators and the last accepted change" do
    for source <- ["", "\n", "\r\nnext"] do
      ctx = start_editor(source)
      send_keys_sync(ctx, "99~")
      assert buffer_content(ctx) == source
      assert buffer_cursor(ctx) == {0, 0}
      refute Buffer.dirty?(ctx.buffer)
    end

    ctx = start_editor("abc\r\n\r\ndef")
    send_keys_sync(ctx, "2~j03~j0.")
    assert buffer_content(ctx) == "ABc\r\n\r\nDEf"
  end

  test "a read-only refusal keeps the prior repeat count and registers" do
    ctx = start_editor("seed\nabc\ndefg\nmnop")
    send_keys_sync(ctx, "\"ayyj02~j0")
    :ok = Buffer.set_read_only(ctx.buffer, true)
    version = Buffer.version(ctx.buffer)

    send_keys_sync(ctx, "4~3.")
    assert buffer_content(ctx) == "seed\nABc\ndefg\nmnop"
    assert buffer_cursor(ctx) == {2, 0}
    assert Buffer.version(ctx.buffer) == version
    assert notice_message(ctx) == "Buffer is read-only"
    assert register(ctx, "") == {"seed\n", :linewise}
    assert register(ctx, "a") == {"seed\n", :linewise}

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "seed\nABc\nDEfg\nmnop"
  end

  test "the command palette toggles one character and records the same repeat" do
    ctx = start_editor("abc\ndef")
    send_keys_sync(ctx, "<Space>:Toggle character case<CR>")
    assert buffer_content(ctx) == "Abc\ndef"
    assert buffer_cursor(ctx) == {0, 1}
    send_keys_sync(ctx, "j0.")
    assert buffer_content(ctx) == "Abc\nDef"
  end

  defp register(ctx, name),
    do: ctx |> editor_state() |> Editing.registers() |> Registers.get(name)
end
