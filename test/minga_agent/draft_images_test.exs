defmodule MingaAgent.DraftImagesTest do
  use ExUnit.Case, async: true

  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Tool.Output.Reference
  alias ReqLLM.Message.ContentPart

  defp reference(n) do
    sha = :crypto.hash(:sha256, "image #{n}") |> Base.encode16(case: :lower)

    %Reference{
      token: "artifact:1:#{String.duplicate("a", 64)}:#{String.duplicate("b", 31)}#{n}",
      media_type: "image/png",
      bytes: 100 * n,
      sha256: sha
    }
  end

  defp attach(images, count) do
    {ids, images} = DraftImages.reserve(images, count)
    numbers = DraftImages.upcoming_numbers(images, count)

    Enum.zip(ids, numbers)
    |> Enum.reduce(images, fn {id, number}, acc ->
      DraftImages.put(acc, id, Image.new(number, reference(number), "/Users/me/#{number}.png"))
    end)
    |> then(&{ids, &1})
  end

  test "numbers start at 1 and are never reused until the draft is reset" do
    {[first, second], images} = attach(DraftImages.new(), 2)
    text = "a " <> DraftImages.marker(first) <> " b " <> DraftImages.marker(second)

    # Removing Image 1 keeps Image 2 as 2, and the next image is 3.
    text = String.replace(text, DraftImages.marker(first), "")
    {[third], images} = attach(images, 1)
    text = text <> DraftImages.marker(third)

    assert DraftImages.labelled(images, text) == "a  b [Image 2][Image 3]"

    reset = DraftImages.reset(images)
    assert DraftImages.upcoming_numbers(reset, 1) == [1]
    {[next], _} = DraftImages.reserve(reset, 1)
    assert next > third
  end

  test "live images are those whose markers are in the text, each once and in order" do
    {[one, two, three], images} = attach(DraftImages.new(), 3)
    unknown = DraftImages.marker(900)

    text =
      DraftImages.marker(three) <>
        "x" <> unknown <> DraftImages.marker(one) <> DraftImages.marker(three)

    assert DraftImages.live_ids(images, text) == [three, one]
    assert images |> DraftImages.live(text) |> DraftImages.fetch(two) == :error
  end

  test "a combining mark typed after a marker does not hide it" do
    {[id], images} = attach(DraftImages.new(), 1)
    assert DraftImages.live_ids(images, DraftImages.marker(id) <> "́") == [id]
  end

  test "builds text and image parts interleaved at the markers, dropping unknown markers" do
    {[one, two], images} = attach(DraftImages.new(), 2)

    text =
      "Compare " <>
        DraftImages.marker(one) <>
        " with " <> DraftImages.marker(two) <> DraftImages.marker(77) <> " please"

    parts = DraftImages.parts(images, text, %{one => "one-bytes", two => "two-bytes"})

    assert [
             %ContentPart{type: :text, text: "Compare [Image 1]"},
             %ContentPart{
               type: :image,
               data: "one-bytes",
               media_type: "image/png",
               metadata: meta1
             },
             %ContentPart{type: :text, text: " with [Image 2]"},
             %ContentPart{type: :image, data: "two-bytes", metadata: meta2},
             %ContentPart{type: :text, text: " please"}
           ] = parts

    ref1 = reference(1)
    assert meta1.label == "[Image 1]"
    assert meta1.filename == "1.png"
    assert meta1.number == 1
    assert meta1.reference == ref1
    assert meta1.sha256 == ref1.sha256
    assert meta1.media_type == "image/png"
    assert meta1.byte_size == ref1.bytes

    ref2 = reference(2)
    assert meta2.label == "[Image 2]"
    assert meta2.filename == "2.png"
    assert meta2.number == 2
    assert meta2.reference == ref2
    assert meta2.sha256 == ref2.sha256
    assert meta2.media_type == "image/png"
    assert meta2.byte_size == ref2.bytes
  end

  test "strip removes every marker character" do
    assert DraftImages.strip("a" <> DraftImages.marker(3) <> "b") == "ab"
    refute DraftImages.markers?("plain 󰋩 text")
  end

  describe "snapshots" do
    test "round-trip images and both counters" do
      {[id], images} = attach(DraftImages.new(), 1)
      text = "see " <> DraftImages.marker(id)

      draft = %DraftSnapshot{
        text: text,
        cursor: {0, byte_size(text)},
        paste_blocks: [],
        attachments: [],
        images: images
      }

      assert {:ok, encoded} = DraftSnapshot.encode(draft)
      assert {:ok, ^draft} = DraftSnapshot.decode(encoded)
      assert DraftSnapshot.references(draft) == [reference(1)]
    end

    test "a snapshot saved before image markers decodes with no images" do
      old = %{
        "version" => 1,
        "text" => "hi",
        "cursor" => [0, 2],
        "paste_blocks" => [],
        "attachments" => []
      }

      assert {:ok, %DraftSnapshot{images: images}} = DraftSnapshot.decode(old)
      assert images == DraftImages.new()
      draft = %DraftSnapshot{text: "hi", cursor: {0, 2}, paste_blocks: [], attachments: []}
      assert DraftSnapshot.encode(draft) == {:ok, old}
    end
  end

  test "reserving past the last object id answers :exhausted instead of raising" do
    near_end = %DraftImages{next_object_id: 0xFFFD}
    assert {[0xFFFD], used} = DraftImages.reserve(near_end, 1)
    assert DraftImages.reserve(used, 1) == :exhausted
    assert DraftImages.reserve(near_end, 2) == :exhausted
  end
end
