defmodule MingaEditor.Commands.CharacterDeleteTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Hammox

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Test.ClipboardFixture
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  for keys <- ["x", "X", "3x", "3X"] do
    test "read-only #{keys} preserves registers, clipboard and the last change" do
      clipboard = ClipboardFixture.start!()
      store = start_supervised!({Agent, fn -> nil end})
      stub(Minga.Clipboard.Mock, :write, fn text -> Agent.update(store, fn _ -> text end) end)
      stub(Minga.Clipboard.Mock, :read, fn -> Agent.get(store, & &1) end)

      ctx = start_editor("seed\nabcdef", clipboard: :unnamedplus, clipboard_server: clipboard)
      send_keys_sync(ctx, "i!<Esc>0\"ayyjll")
      seed = {"!seed\n", :linewise}
      assert register(ctx, "") == seed
      assert register(ctx, "a") == seed
      assert Clipboard.read(clipboard) == elem(seed, 0)
      :ok = Buffer.set_read_only(ctx.buffer, true)
      version = Buffer.version(ctx.buffer)

      send_keys_sync(ctx, "\"a" <> unquote(keys))
      assert buffer_content(ctx) == "!seed\nabcdef"
      assert buffer_cursor(ctx) == {1, 2}
      assert Buffer.version(ctx.buffer) == version

      assert {register(ctx, ""), register(ctx, "a"), Clipboard.read(clipboard)} ==
               {seed, seed, elem(seed, 0)}

      assert editor_mode(ctx) == :normal

      :ok = Buffer.set_read_only(ctx.buffer, false)
      send_keys_sync(ctx, "0.")
      assert buffer_content(ctx) == "!seed\n!abcdef"
    end
  end

  test "counted x and X stop at the content boundary and register whole graphemes" do
    source = "e\u0301界🇦🇧z\r\nnext"

    for {keys, content, cursor, removed} <- [
          {"l2x", "e\u0301z\r\nnext", {0, 3}, "界🇦🇧"},
          {"l999999x", "e\u0301\r\nnext", {0, 3}, "界🇦🇧z"},
          {"lll999999X", "z\r\nnext", {0, 0}, "e\u0301界🇦🇧"},
          {"j0X", source, {1, 0}, nil}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == content
      assert buffer_cursor(ctx) == cursor

      if removed do
        assert register(ctx, "") == {removed, :charwise}
        send_keys_sync(ctx, "u")
        assert buffer_content(ctx) == source
      else
        assert register(ctx, "") == nil
        refute Buffer.dirty?(ctx.buffer)
      end
    end
  end

  test "a large counted multibyte deletion publishes one delta and undoes as one edit" do
    removed = String.duplicate("e\u0301界🇦🇧", 64)
    stop = 3 + byte_size(removed)
    source = "pre" <> removed <> "post\r\nnext"
    expected_delta = Minga.Buffer.EditDelta.deletion(3, stop, {0, 3}, {0, stop})

    for {keys, col} <- [{"192x", 3}, {"192X", stop}] do
      ctx = start_editor(source)
      :ok = Buffer.move_to(ctx.buffer, {0, col})
      version = Buffer.version(ctx.buffer)

      send_keys_sync(ctx, keys)
      assert Buffer.version(ctx.buffer) == version + 1
      assert {:ok, [^expected_delta]} = Buffer.consume_edit_deltas(ctx.buffer, :test)
      assert buffer_content(ctx) == "prepost\r\nnext"
      assert buffer_cursor(ctx) == {0, 3}
      assert register(ctx, "") == {removed, :charwise}

      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == source
    end
  end

  test "counted deletion groups odd regional indicator runs in their original reading order" do
    source = "a🇦🇧🇨🇩🇪z\r\nnext"

    for {keys, content, cursor, removed} <- [
          {"l2x", "a🇪z\r\nnext", {0, 1}, "🇦🇧🇨🇩"},
          {"llll2X", "a🇦🇧z\r\nnext", {0, 9}, "🇨🇩🇪"}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == content
      assert buffer_cursor(ctx) == cursor
      assert register(ctx, "") == {removed, :charwise}
    end
  end

  test "s substitutes counted graphemes without removing the CRLF separator" do
    ctx = start_editor("e\u0301界z\r\nnext")
    send_keys_sync(ctx, "l9s")
    assert editor_mode(ctx) == :insert
    assert buffer_content(ctx) == "e\u0301\r\nnext"
    assert register(ctx, "") == {"界z", :charwise}

    send_keys_sync(ctx, "!<Esc>")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "e\u0301!\r\nnext"
  end

  test "x on an empty CRLF row preserves the register and s can insert there" do
    ctx = start_editor("seed\r\n\r\nnext")
    send_keys_sync(ctx, "yyj0x")
    assert buffer_content(ctx) == "seed\r\n\r\nnext"
    assert register(ctx, "") == {"seed\n", :linewise}
    refute Buffer.dirty?(ctx.buffer)

    send_keys_sync(ctx, "s!<Esc>")
    assert buffer_content(ctx) == "seed\r\n!\r\nnext"
    assert register(ctx, "") == {"seed\n", :linewise}
  end

  test "dot repeats a committed named and counted character deletion" do
    ctx = start_editor("abcdef\nuvwxyz")
    send_keys_sync(ctx, "\"a2xj0.")
    assert buffer_content(ctx) == "cdef\nwxyz"
    assert register(ctx, "a") == {"uv", :charwise}
    assert register(ctx, "") == {"uv", :charwise}
  end

  test "read-only s stays in Normal and retains the previous change" do
    ctx = start_editor("seed\nabc")
    send_keys_sync(ctx, "i!<Esc>yyj")
    :ok = Buffer.set_read_only(ctx.buffer, true)
    version = Buffer.version(ctx.buffer)

    send_keys_sync(ctx, "2s")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "!seed\nabc"
    assert Buffer.version(ctx.buffer) == version
    assert register(ctx, "") == {"!seed\n", :linewise}
    assert notice_message(ctx) == "Buffer is read-only"

    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, "0.")
    assert buffer_content(ctx) == "!seed\n!abc"
  end

  defp register(ctx, name) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get(name)
  end
end
