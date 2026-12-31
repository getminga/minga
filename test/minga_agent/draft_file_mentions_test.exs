defmodule MingaAgent.DraftFileMentionsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.DraftFileMentions
  alias MingaAgent.DraftImages

  test "marker codepoints and wire object ids are disjoint from images, pastes, and Nerd Fonts v3" do
    {:ok, id, table} =
      DraftFileMentions.add(DraftFileMentions.new(), "lib/minga/buffer/author.ex")

    assert id == 0x20001
    assert DraftFileMentions.object_id_in_range?(id)
    refute DraftFileMentions.object_id_in_range?(1)
    refute DraftFileMentions.object_id_in_range?(0x10000)

    marker = DraftFileMentions.marker(id)
    <<cp::utf8>> = marker

    # Above Nerd Fonts v3 (U+F1AF0), below noncharacters (U+FFFFE), and outside DraftImages (U+100000..U+10FFFD).
    assert cp > 0xF1AF0
    assert cp < 0xFFFFE
    assert DraftImages.object_id(cp) == :error
    assert DraftFileMentions.object_id(cp) == {:ok, id}
    assert DraftFileMentions.fetch(table, id) == {:ok, "lib/minga/buffer/author.ex"}
  end

  test "expands known markers to @path, drops unknown markers, and shifts cursor byte offset" do
    {:ok, id, table} =
      DraftFileMentions.add(DraftFileMentions.new(), "lib/minga/buffer/author.ex")

    marker = DraftFileMentions.marker(id)
    unknown = DraftFileMentions.marker(id + 1)

    text = "check #{marker} #{unknown} please"
    assert DraftFileMentions.expand(table, text) == "check @lib/minga/buffer/author.ex  please"

    {expanded, cursor} =
      DraftFileMentions.expand_with_cursor(table, "a #{marker} b", {0, byte_size("a #{marker} ")})

    assert expanded == "a @lib/minga/buffer/author.ex b"
    assert cursor == {0, byte_size("a @lib/minga/buffer/author.ex ")}
  end

  test "reset clears stored paths while advancing next_object_id so old markers stay unknown" do
    {:ok, first_id, table} = DraftFileMentions.add(DraftFileMentions.new(), "a.ex")
    reset_table = DraftFileMentions.reset(table)
    assert DraftFileMentions.empty?(reset_table)
    assert DraftFileMentions.fetch(reset_table, first_id) == :error

    {:ok, second_id, _table2} = DraftFileMentions.add(reset_table, "b.ex")
    assert second_id > first_id
  end

  test "strip removes smuggled markers and spoken_label names a file reference rather than a snapshot" do
    {:ok, id, _table} =
      DraftFileMentions.add(DraftFileMentions.new(), "lib/minga/buffer/author.ex")

    marker = DraftFileMentions.marker(id)
    assert DraftFileMentions.strip("hi #{marker}!") == "hi !"

    assert DraftFileMentions.display_label("lib/minga/buffer/author.ex") ==
             "󰈔  lib/minga/buffer/author.ex"

    assert DraftFileMentions.spoken_label("lib/minga/buffer/author.ex") ==
             "File mention: lib/minga/buffer/author.ex"
  end
end
