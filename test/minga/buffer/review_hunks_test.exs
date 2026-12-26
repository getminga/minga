defmodule Minga.Buffer.ReviewHunksTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.{Document, ReviewHunks}

  test "large pure additions and deletions are not subject to the rewrite budget" do
    text = String.duplicate("repeat\n", 350)
    added = Document.new(text <> "repeat\n")
    deleted = Document.new("repeat\n")

    assert {:ok, [%{type: :added, start_line: 0, count: 350, old_count: 0, old_lines: []}]} =
             ReviewHunks.project(added, [{0, byte_size(text), ""}])

    assert {:ok,
            [%{type: :deleted, start_line: 0, count: 0, old_count: 350, old_lines: old_lines}]} =
             ReviewHunks.project(deleted, [{0, 0, text}])

    assert old_lines == List.duplicate("repeat", 350)
  end

  test "an unrelated repeated line cannot absorb a partially changed line at its own anchor" do
    document = Document.new("same\nsame!")

    assert {:ok,
            [
              %{type: :added, start_line: 0, count: 1, old_count: 0},
              %{type: :modified, start_line: 1, count: 1, old_lines: ["same"]}
            ]} = ReviewHunks.project(document, [{0, 5, ""}, {9, 1, ""}])
  end

  test "large rewrites with no shared lines honor the bounded Myers budget" do
    current = String.duplicate("new\n", 129)
    before = String.duplicate("old\n", 129)

    assert :unavailable =
             ReviewHunks.project(Document.new(current), [{0, byte_size(current), before}])
  end

  test "adding or removing a last line after a newline counts no phantom line" do
    for {live_text, inverse, counts} <- [
          {"a\nb", {2, 1, ""}, {1, 1, 0}},
          {"a\n", {2, 0, "b"}, {1, 0, 1}},
          {"a\n\n", {2, 1, ""}, {1, 1, 0}},
          {"a\n", {2, 0, "\n"}, {1, 0, 1}}
        ] do
      assert ReviewHunks.summarize(Document.new(live_text), [inverse]) == counts
    end
  end

  test "a final newline change projects the final empty editor row" do
    assert {:ok, [%{type: :added, start_line: 1, count: 1, old_count: 0}]} =
             ReviewHunks.project(Document.new("one\n"), [{3, 1, ""}])

    assert {:ok, [%{type: :deleted, start_line: 1, count: 0, old_lines: [""]}]} =
             ReviewHunks.project(Document.new("one"), [{3, 0, "\n"}])
  end
end
