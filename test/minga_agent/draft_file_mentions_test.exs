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

  test "extract_prompt_mentions preserves exact pill paths with trailing punctuation and spaces" do
    {:ok, first_id, table} = DraftFileMentions.add(DraftFileMentions.new(), "lib/first.ex")
    {:ok, space_id, table} = DraftFileMentions.add(table, "my notes.md")

    first = DraftFileMentions.marker(first_id)
    spaced = DraftFileMentions.marker(space_id)

    {expanded_comma, comma_mentions} =
      DraftFileMentions.extract_prompt_mentions(table, "See #{first}, please")

    assert expanded_comma == "See @lib/first.ex, please"
    assert [%{path: "lib/first.ex", start_col: 4, end_col: 17}] = comma_mentions

    {expanded_space, space_mentions} =
      DraftFileMentions.extract_prompt_mentions(table, "Check #{spaced} and @lib/other.ex")

    assert expanded_space == "Check @my notes.md and @lib/other.ex"

    assert [
             %{path: "my notes.md", start_col: 6, end_col: 18},
             %{path: "lib/other.ex", start_col: 23, end_col: 36}
           ] = space_mentions

    tmp = Path.join(System.tmp_dir!(), "minga-pill-resolve-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "lib"))
    on_exit(fn -> File.rm_rf(tmp) end)
    File.write!(Path.join(tmp, "lib/first.ex"), "defmodule First, do: :ok")
    {:ok, root} = Minga.Project.Root.directory(tmp)

    assert {:ok, resolved} =
             MingaAgent.FileMention.resolve_prompt(expanded_comma, root, mentions: comma_mentions)

    assert resolved =~ "defmodule First, do: :ok"
    assert String.ends_with?(resolved, "See , please")
  end

  test "extract_prompt_mentions keeps locked pills quoted in inline or fenced code literal" do
    {:ok, id, table} = DraftFileMentions.add(DraftFileMentions.new(), "lib/first.ex")
    marker = DraftFileMentions.marker(id)

    {inline_expanded, inline_mentions} =
      DraftFileMentions.extract_prompt_mentions(table, "Quote `#{marker}` here")

    assert inline_expanded == "Quote `@lib/first.ex` here"
    assert inline_mentions == []

    {fenced_expanded, fenced_mentions} =
      DraftFileMentions.extract_prompt_mentions(table, "Example:\n```\n#{marker}\n```")

    assert fenced_expanded == "Example:\n```\n@lib/first.ex\n```"
    assert fenced_mentions == []

    {mixed_expanded, mixed_mentions} =
      DraftFileMentions.extract_prompt_mentions(table, "Quote `#{marker}` and send #{marker}")

    assert mixed_expanded == "Quote `@lib/first.ex` and send @lib/first.ex"
    assert [%{path: "lib/first.ex", start_col: 31, end_col: 44}] = mixed_mentions
  end
end
