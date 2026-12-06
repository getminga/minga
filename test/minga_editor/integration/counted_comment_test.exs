defmodule MingaEditor.Integration.CountedCommentTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  test "3gcc toggles exactly three rows and one undo restores them" do
    original = "before\n  first\n  second\n  third\nafter"
    ctx = start_editor(original)

    send_keys_sync(ctx, "j3gcc")
    assert buffer_content(ctx) == "before\n  # first\n  # second\n  # third\nafter"
    assert editor_mode(ctx) == :normal
    assert Buffer.author_at(ctx.buffer, {1, 0}) == :unattributed
    assert Buffer.author_at(ctx.buffer, {1, 2}) == :you
    assert Buffer.author_at(ctx.buffer, {1, 4}) == :unattributed
    assert Buffer.author_at(ctx.buffer, {2, 4}) == :unattributed
    assert Buffer.author_at(ctx.buffer, {4, 0}) == :unattributed

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == original
  end

  test "combined counts toggle mixed rows as one range and uncomment in one undo step" do
    original = "  one\n  # two\n\n    three\n  four\n  five\noutside"
    commented = "  # one\n  # # two\n\n  #   three\n  # four\n  # five\noutside"
    ctx = start_editor(original)

    send_keys_sync(ctx, "2gc3c")
    assert buffer_content(ctx) == commented

    send_keys_sync(ctx, "gg2gc3c")
    assert buffer_content(ctx) == original

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == commented

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == original
  end

  test "motion count past EOF preserves CRLF and blank rows" do
    original = "before\r\none\r\n\r\ntwo\r\n"
    ctx = start_editor(original)

    send_keys_sync(ctx, "jgc9c")
    assert buffer_content(ctx) == "before\r\n# one\r\n\r\n# two\r\n"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == original
  end

  test "gcc toggles the current row; counted blank ranges stay unchanged" do
    ctx = start_editor("one\n\n  \ntwo")

    send_keys_sync(ctx, "gcc")
    assert buffer_content(ctx) == "# one\n\n  \ntwo"

    send_keys_sync(ctx, "gccj2gcc")
    assert buffer_content(ctx) == "one\n\n  \ntwo"
  end

  test "a document motion uses the same grouped line toggle" do
    original = "outside\n# one\n# two"
    ctx = start_editor(original)

    send_keys_sync(ctx, "jgcG")
    assert buffer_content(ctx) == "outside\none\ntwo"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == original
  end
end
