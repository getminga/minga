defmodule MingaEditor.Integration.InsertNewlineIntegrityTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  for {append, end_append} <- [{"a", "$a"}, {"A", "A"}], separator <- ["\n", "\r\n"] do
    test "#{append} then Enter on a blank #{inspect(separator)} row keeps the next row intact" do
      separator = unquote(separator)
      ctx = start_editor(Enum.join(["first", "", "\t世界", ""], separator))

      send_keys_sync(ctx, "j#{unquote(append)}")
      assert editor_mode(ctx) == :insert
      assert buffer_cursor(ctx) == {1, 0}

      send_keys_sync(ctx, "<CR>new<Esc>")
      assert buffer_content(ctx) == Enum.join(["first", "", "new", "\t世界", ""], separator)
      assert buffer_cursor(ctx) == {2, 2}
    end

    test "#{append} stays on an empty final #{inspect(separator)} row" do
      separator = unquote(separator)
      ctx = start_editor("first" <> separator)

      send_keys_sync(ctx, "j#{unquote(append)}new<Esc>")
      assert buffer_content(ctx) == "first" <> separator <> "new"
      assert buffer_cursor(ctx) == {1, 2}
    end

    test "#{append} appends after the last Unicode grapheme before #{inspect(separator)}" do
      separator = unquote(separator)
      ctx = start_editor(Enum.join(["\t界é", "next"], separator))

      send_keys_sync(ctx, unquote(end_append))
      assert buffer_cursor(ctx) == {0, byte_size("\t界é")}

      send_keys_sync(ctx, "<CR>new<Esc>")
      assert buffer_content(ctx) == Enum.join(["\t界é", "\tnew", "next"], separator)
      assert buffer_cursor(ctx) == {1, 3}
    end
  end

  test "a inserts after a Unicode grapheme in the middle of a row" do
    ctx = start_editor("界énext\r\nother")
    send_keys_sync(ctx, "anew<Esc>")
    assert buffer_content(ctx) == "界newénext\r\nother"
    assert buffer_cursor(ctx) == {0, 5}
  end

  test "normal l stays at the row boundary and Insert Right can cross it" do
    ctx = start_editor("first\r\n\r\nnext")
    send_keys_sync(ctx, "jl")
    send_key_sync(ctx, 57_351)
    assert buffer_cursor(ctx) == {1, 0}

    send_keys_sync(ctx, "i")
    send_key_sync(ctx, 57_351)
    send_keys_sync(ctx, "new<Esc>")
    assert buffer_content(ctx) == "first\r\n\r\nnewnext"
    assert buffer_cursor(ctx) == {2, 2}
  end
end
