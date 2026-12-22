defmodule MingaAgent.Session.QueuedInputSummaryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.QueuedInputSummary
  alias ReqLLM.Message.ContentPart

  test "a long message keeps its first lines as typed and counts the rest" do
    text = "def retry do\n  :ok\nend\n\nmore\nand more\n\n\n"
    summary = QueuedInputSummary.new({3, 2, text, [], nil}, :follow_up)

    assert summary.identity == {3, 2}
    assert summary.preview == "def retry do\n  :ok\nend\n"
    assert summary.more_lines == 2
    assert summary.attachments == []
    assert summary.attachment_count == 0
  end

  test "a short message has nothing more, and an authored source is what the preview shows" do
    summary =
      QueuedInputSummary.new({1, 1, "resolved @file text", [], "fix @lib/a.ex"}, :steering)

    assert {summary.preview, summary.more_lines} == {"fix @lib/a.ex", 0}
  end

  test "attachments are listed by label, then one Image per image" do
    content = [ContentPart.text("see these"), ContentPart.image(<<0, 1>>, "image/png")]
    snapshot = {:file, "lib/retry.ex", "lib/retry.ex", 1, "contents"}
    summary = QueuedInputSummary.new({1, 1, content, [snapshot], nil}, :follow_up)

    assert summary.preview == "see these"
    assert summary.attachments == ["lib/retry.ex", "Image"]
    assert summary.attachment_count == 2
  end

  test "a very long line is cut at a character boundary" do
    summary = QueuedInputSummary.new({1, 1, String.duplicate("λ", 3_000), [], nil}, :follow_up)

    assert byte_size(summary.preview) <= 2_048
    assert String.ends_with?(summary.preview, "…")
    assert String.valid?(summary.preview)
  end
end
