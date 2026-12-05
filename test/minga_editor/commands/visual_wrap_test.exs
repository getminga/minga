defmodule MingaEditor.Commands.VisualWrapTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  test "wraps a multibyte grapheme and leaves the caret on the opening delimiter" do
    for grapheme <- ["é", "👩🏽‍💻", "e\u0301"] do
      ctx = start_editor("a#{grapheme}z")
      send_keys_sync(ctx, "lv(")
      assert buffer_content(ctx) == "a(#{grapheme})z"
      assert buffer_cursor(ctx) == {0, 1}
      assert editor_mode(ctx) == :normal
    end
  end

  test "linewise wrapping from mid-line includes the entire row but not its separator" do
    for separator <- ["\n", "\r\n"] do
      ctx = start_editor("before#{separator}abcé#{separator}after")
      send_keys_sync(ctx, "jlV(")
      assert buffer_content(ctx) == "before#{separator}(abcé)#{separator}after"
      assert buffer_cursor(ctx) == {1, 0}
    end
  end

  test "successive wraps are individual undo steps and redo restores both delimiters" do
    ctx = start_editor("abc")
    send_keys_sync(ctx, "lv(v[")
    assert buffer_content(ctx) == "a[(]b)c"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "a(b)c"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "abc"
    send_keys_sync(ctx, "<C-r>")
    assert buffer_content(ctx) == "a(b)c"
    assert buffer_cursor(ctx) == {0, 1}
    send_keys_sync(ctx, "<C-r>")
    assert buffer_content(ctx) == "a[(]b)c"
  end

  test "wrapping preserves a mark on an interior row through undo and redo" do
    ctx = start_editor("abc\ndef\nghi")
    send_keys_sync(ctx, "jlmagg0vjj(")
    assert buffer_content(ctx) == "(abc\ndef\ng)hi"
    send_keys_sync(ctx, "`a")
    assert buffer_cursor(ctx) == {1, 1}

    send_keys_sync(ctx, "u`a")
    assert buffer_content(ctx) == "abc\ndef\nghi"
    assert buffer_cursor(ctx) == {1, 1}
    send_keys_sync(ctx, "<C-r>`a")
    assert buffer_content(ctx) == "(abc\ndef\ng)hi"
    assert buffer_cursor(ctx) == {1, 1}
  end

  test "reversed characterwise selection spans full graphemes and preserves line separators" do
    for separator <- ["\n", "\r\n"] do
      ctx = start_editor("xé#{separator}👩🏽‍💻y#{separator}tail")
      send_keys_sync(ctx, "j0vkl[")
      assert buffer_content(ctx) == "x[é#{separator}👩🏽‍💻]y#{separator}tail"
      assert buffer_cursor(ctx) == {0, 1}
    end
  end

  test "reversed linewise selection wraps all selected rows, including empty rows" do
    ctx = start_editor("head\nabc\n\ntail\nend")
    send_keys_sync(ctx, "jjjllVkk(")
    assert buffer_content(ctx) == "head\n(abc\n\ntail)\nend"
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "wrapping an empty row leaves the adjacent separator outside the delimiters" do
    for {key, separator} <- [{"v", "\n"}, {"V", "\n"}, {"v", "\r\n"}, {"V", "\r\n"}] do
      ctx = start_editor("head#{separator}#{separator}tail")
      send_keys_sync(ctx, "j#{key}(")
      assert buffer_content(ctx) == "head#{separator}()#{separator}tail"
      assert buffer_cursor(ctx) == {1, 0}
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == "head#{separator}#{separator}tail"
    end
  end

  test "characterwise wrapping the last grapheme leaves the following separator intact" do
    for separator <- ["\n", "\r\n", ""] do
      ctx = start_editor("aé#{separator}")
      send_keys_sync(ctx, "$v(")
      assert buffer_content(ctx) == "a(é)#{separator}"
      assert buffer_cursor(ctx) == {0, 1}
    end
  end

  test "read-only wrapping does not mutate the text or create an undo entry" do
    ctx = start_editor("abc")
    send_keys_sync(ctx, "i!<Esc>0")
    :ok = Buffer.set_read_only(ctx.buffer, true)
    version = Buffer.version(ctx.buffer)
    send_keys_sync(ctx, "vll(")
    assert buffer_content(ctx) == "!abc"
    assert buffer_cursor(ctx) == {0, 2}
    assert Buffer.version(ctx.buffer) == version
    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "abc"
  end
end
