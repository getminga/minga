defmodule MingaEditor.Commands.NormalReplaceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  test "replacement targets are literal even when bound in Normal mode" do
    for {keys, expected, cursor} <- [
          {"rdw", "dlpha beta", {0, 6}},
          {"ro!", "olpha beta", {0, 0}},
          {"r0", "0lpha beta", {0, 0}},
          {"r ", " lpha beta", {0, 0}},
          {"r:", ":lpha beta", {0, 0}},
          {"r界", "界lpha beta", {0, 0}}
        ] do
      ctx = start_editor("alpha beta")
      send_keys_sync(ctx, keys)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == expected
      assert buffer_cursor(ctx) == cursor
    end
  end

  test "non-text targets cancel the count and leave the next normal command independent" do
    for {codepoint, mods} <- [{27, 0}, {57_352, 0}, {0xF704, 0}, {?d, 2}, {?s, 2}, {?z, 8}] do
      ctx = start_editor("alpha beta")
      send_keys_sync(ctx, "3r")
      send_key_sync(ctx, codepoint, mods)
      assert buffer_content(ctx) == "alpha beta"
      assert buffer_cursor(ctx) == {0, 0}
      assert editor_mode(ctx) == :normal

      send_keys_sync(ctx, "w")
      assert buffer_content(ctx) == "alpha beta"
      assert buffer_cursor(ctx) == {0, 6}
    end
  end

  test "an interrupted replacement does not leak its count into the next dot change" do
    ctx = start_editor("abcdef\nghijkl")
    send_keys_sync(ctx, "3r")
    send_key_sync(ctx, 7)
    send_keys_sync(ctx, "xj0.")
    assert buffer_content(ctx) == "bcdef\nhijkl"
  end

  test "Ctrl-G cancellation of a pending replacement survives macro replay" do
    ctx = start_editor("alpha beta\nbravo delta")
    send_keys_sync(ctx, "qar")
    send_key_sync(ctx, 7)
    send_keys_sync(ctx, "wqj0@a")

    assert buffer_content(ctx) == "alpha beta\nbravo delta"
    assert buffer_cursor(ctx) == {1, 6}
  end

  test "a recorded dot repeats the counted replacement only once" do
    ctx = start_editor("abcdefghij\nABCDEFGHIJ")
    send_keys_sync(ctx, "3rxqa.q")
    assert buffer_content(ctx) == "xxxxxfghij\nABCDEFGHIJ"

    send_keys_sync(ctx, "j0@a")
    assert buffer_content(ctx) == "xxxxxfghij\nxxxDEFGHIJ"
    assert buffer_cursor(ctx) == {1, 2}
  end

  test "a counted replacement commits one delta, preserves yanks, and undoes separately" do
    ctx = start_editor("seed\ne\u0301界🇦🇧z\r\nnext")
    send_keys_sync(ctx, "\"ayyj0")
    version = Buffer.version(ctx.buffer)
    send_keys_sync(ctx, "3ré")
    assert buffer_content(ctx) == "seed\néééz\r\nnext"
    assert buffer_cursor(ctx) == {1, 4}
    assert Buffer.version(ctx.buffer) == version + 1
    assert {:ok, [delta]} = Buffer.consume_edit_deltas(ctx.buffer, :test)
    assert delta.inserted_text == "ééé"
    assert delta.old_end_position == {1, 14}
    assert delta.new_end_position == {1, 6}
    assert register(ctx, "") == {"seed\n", :linewise}
    assert register(ctx, "a") == {"seed\n", :linewise}

    send_keys_sync(ctx, "0r!u")
    assert buffer_content(ctx) == "seed\néééz\r\nnext"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "seed\ne\u0301界🇦🇧z\r\nnext"
  end

  test "dot repeats the accepted replacement with its count, or a new count" do
    ctx = start_editor("abcdef\nuvwxyz\n123456")
    send_keys_sync(ctx, "3rxj0.j02.")
    assert buffer_content(ctx) == "xxxdef\nxxxxyz\nxx3456"
    assert buffer_cursor(ctx) == {2, 1}
  end

  test "an oversized count changes nothing and invalidates the prior dot change as in Vim" do
    ctx = start_editor("abc\r\nghijkl")
    send_keys_sync(ctx, "rz")
    version = Buffer.version(ctx.buffer)
    send_keys_sync(ctx, "4rx")
    assert buffer_content(ctx) == "zbc\r\nghijkl"
    assert buffer_cursor(ctx) == {0, 0}
    assert Buffer.version(ctx.buffer) == version

    send_keys_sync(ctx, "j0.")
    assert buffer_content(ctx) == "zbc\r\nghijkl"
  end

  test "read-only refusal keeps the prior dot change" do
    ctx = start_editor("abcdef\nghijkl")
    send_keys_sync(ctx, "rz")
    :ok = Buffer.set_read_only(ctx.buffer, true)
    version = Buffer.version(ctx.buffer)
    send_keys_sync(ctx, "3rx")
    assert buffer_content(ctx) == "zbcdef\nghijkl"
    assert Buffer.version(ctx.buffer) == version
    assert notice_message(ctx) == "Buffer is read-only"

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, "j0.")
    assert buffer_content(ctx) == "zbcdef\nzhijkl"
  end

  test "Enter and Tab are explicit replacement targets" do
    ctx = start_editor("abcdef\r\nnext")
    send_keys_sync(ctx, "3r<CR>")
    assert buffer_content(ctx) == "\r\ndef\r\nnext"
    assert buffer_cursor(ctx) == {1, 0}
    assert {:ok, :tabs} = Buffer.set_option(ctx.buffer, :indent_with, :tabs)
    send_keys_sync(ctx, "2r\t")
    assert buffer_content(ctx) == "\r\n\t\tf\r\nnext"
    assert buffer_cursor(ctx) == {1, 1}
  end

  test "Tab expands each replacement to the next tabstop when indenting with spaces" do
    ctx = start_editor("abcdef")
    assert {:ok, :spaces} = Buffer.set_option(ctx.buffer, :indent_with, :spaces)
    assert {:ok, 4} = Buffer.set_option(ctx.buffer, :tab_width, 4)
    send_keys_sync(ctx, "l2r\t")
    assert buffer_content(ctx) == "a       def"
    assert buffer_cursor(ctx) == {0, 7}
  end

  defp register(ctx, name),
    do: ctx |> editor_state() |> Editing.registers() |> Registers.get(name)
end
