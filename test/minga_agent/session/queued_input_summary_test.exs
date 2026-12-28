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

  test "composer image parts keep metadata and sequential byte spans inside preview" do
    sha1 = String.duplicate("a", 64)
    sha2 = String.duplicate("b", 64)

    ref1 = %MingaAgent.Tool.Output.Reference{
      token: "artifact:1:#{String.duplicate("1", 64)}:#{String.duplicate("2", 32)}",
      media_type: "image/png",
      bytes: 1200,
      sha256: sha1
    }

    content = [
      ContentPart.text("Compare [Image 1] and later"),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "/tmp/before.png",
        media_type: "image/png",
        byte_size: 1200,
        sha256: sha1,
        reference: ref1
      }),
      ContentPart.text("\nline 2\nline 3\nline 4\nline 5 [Image 2]"),
      ContentPart.image(<<2, 3>>, "image/png", %{
        label: "[Image 2]",
        filename: "/tmp/after.png",
        media_type: "image/png",
        byte_size: 800,
        sha256: sha2,
        reference: nil
      })
    ]

    authored = "Compare [Image 1] and later\nline 2\nline 3\nline 4\nline 5 [Image 2]"
    summary = QueuedInputSummary.new({7, 1, content, [], authored}, :follow_up)

    assert [first, second] = summary.images
    assert first.filename == "before.png"
    assert first.sha256 == sha1
    assert first.reference == ref1

    assert binary_part(summary.preview, first.start_byte, first.end_byte - first.start_byte) ==
             "[Image 1]"

    # Second image falls on line 5, past the 4-line preview cutoff.
    assert second.filename == "after.png"
    assert {second.start_byte, second.end_byte} == {0, 0}
    assert summary.more_lines == 1
  end

  test "interleaved text parts are all joined when source is nil so later image spans match" do
    sha1 = String.duplicate("a", 64)
    sha2 = String.duplicate("b", 64)

    content = [
      ContentPart.text("First [Image 1]"),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "first.png",
        media_type: "image/png",
        byte_size: 100,
        sha256: sha1
      }),
      ContentPart.text(" then [Image 2]"),
      ContentPart.image(<<2, 3>>, "image/png", %{
        label: "[Image 2]",
        filename: "second.png",
        media_type: "image/png",
        byte_size: 200,
        sha256: sha2
      })
    ]

    summary = QueuedInputSummary.new({8, 1, content, [], nil}, :follow_up)
    assert summary.preview == "First [Image 1] then [Image 2]"
    assert [first, second] = summary.images

    assert binary_part(summary.preview, first.start_byte, first.end_byte - first.start_byte) ==
             "[Image 1]"

    assert binary_part(summary.preview, second.start_byte, second.end_byte - second.start_byte) ==
             "[Image 2]"
  end

  test "literal typed [Image 1] before the real attachment does not steal the image span" do
    sha = String.duplicate("e", 64)

    content = [
      ContentPart.text("Please compare [Image 1] with this: [Image 1]"),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "real.png",
        media_type: "image/png",
        byte_size: 300,
        sha256: sha
      })
    ]

    authored = "Please compare [Image 1] with this: [Image 1]"
    summary = QueuedInputSummary.new({9, 1, content, [], authored}, :follow_up)

    assert [image] = summary.images
    assert image.start_byte == byte_size("Please compare [Image 1] with this: ")
    assert image.end_byte == byte_size(authored)

    assert binary_part(summary.preview, image.start_byte, image.end_byte - image.start_byte) ==
             "[Image 1]"
  end

  test "real attachment clipped below the 4-line cutoff stays {0, 0} even when literal label appears in preview" do
    sha = String.duplicate("f", 64)
    full = "Literal [Image 1] on line 1\nline 2\nline 3\nline 4\nreal [Image 1]"

    content = [
      ContentPart.text(full),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "below_fold.png",
        media_type: "image/png",
        byte_size: 400,
        sha256: sha
      })
    ]

    summary = QueuedInputSummary.new({10, 1, content, [], full}, :follow_up)
    assert [image] = summary.images
    assert {image.start_byte, image.end_byte} == {0, 0}
  end

  test "image plus appended text snapshot preserves exact marker position after literal [Image 1] and keeps 5th-line image clipped" do
    sha1 = String.duplicate("a", 64)
    sha2 = String.duplicate("b", 64)
    snapshot = {:selection, "lib/retry.ex:1-4", "lib/retry.ex:1-4", 1, "def retry, do: :ok"}

    authored_inline = "Please compare [Image 1] with this: [Image 1]"

    parts_inline = [
      ContentPart.text(authored_inline),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "real.png",
        media_type: "image/png",
        byte_size: 300,
        sha256: sha1,
        start_byte: byte_size("Please compare [Image 1] with this: "),
        end_byte: byte_size(authored_inline)
      }),
      ContentPart.text("\n\nAttached selection: lib/retry.ex:1-4\ndef retry, do: :ok")
    ]

    summary_inline =
      QueuedInputSummary.new({11, 1, parts_inline, [snapshot], authored_inline}, :follow_up)

    assert [inline_img] = summary_inline.images
    assert inline_img.start_byte == byte_size("Please compare [Image 1] with this: ")
    assert inline_img.end_byte == byte_size(authored_inline)
    assert summary_inline.attachments == ["lib/retry.ex:1-4", "Image"]

    authored_clipped = "Literal [Image 1] on line 1\nline 2\nline 3\nline 4\nreal [Image 1]"

    parts_clipped = [
      ContentPart.text(authored_clipped),
      ContentPart.image(<<0, 1>>, "image/png", %{
        label: "[Image 1]",
        filename: "line5.png",
        media_type: "image/png",
        byte_size: 400,
        sha256: sha2
      }),
      ContentPart.text("\n\nAttached selection: lib/retry.ex:1-4\ndef retry, do: :ok")
    ]

    summary_clipped =
      QueuedInputSummary.new({12, 1, parts_clipped, [snapshot], authored_clipped}, :follow_up)

    assert [clipped_img] = summary_clipped.images
    assert {clipped_img.start_byte, clipped_img.end_byte} == {0, 0}
  end

  test "expanded @file mention before a pasted image preserves authored marker offset after literal [Image 1]" do
    alias MingaAgent.DraftImages
    alias MingaAgent.DraftImages.Image

    ref = %MingaAgent.Tool.Output.Reference{
      token: "artifact:1:#{String.duplicate("1", 64)}:#{String.duplicate("2", 32)}",
      media_type: "image/png",
      bytes: 256,
      sha256: String.duplicate("9", 64)
    }

    {[object_id], images} = DraftImages.reserve(DraftImages.new(), 1)
    images = DraftImages.put(images, object_id, Image.new(1, ref, "/Users/me/shot.png"))

    marker = DraftImages.marker(object_id)
    authored_raw = "Literal [Image 1], compare @notes.txt to this: #{marker}"

    expanded_provider_text =
      "Literal [Image 1], compare Paragraph one of notes.txt.\n\nParagraph two of notes.txt. to this: #{marker}"

    {authored_labelled, authored_spans} = DraftImages.labelled_with_spans(images, authored_raw)

    provider_parts =
      DraftImages.parts(images, expanded_provider_text, %{object_id => <<0, 1>>}, authored_spans)

    summary = QueuedInputSummary.new({13, 1, provider_parts, [], authored_labelled}, :follow_up)
    assert [image] = summary.images
    assert image.start_byte == byte_size("Literal [Image 1], compare @notes.txt to this: ")
    assert image.end_byte == byte_size(authored_labelled)

    assert binary_part(summary.preview, image.start_byte, image.end_byte - image.start_byte) ==
             "[Image 1]"
  end
end
