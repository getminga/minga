defmodule MingaAgent.DraftAttachmentTest do
  use ExUnit.Case, async: true

  alias MingaAgent.DraftAttachment

  test "accepts 128 small text attachments but refuses one more" do
    attachment = {:selection, "note.ex", "Selection", "selected text"}
    batch = List.duplicate(attachment, 128)

    assert :ok = DraftAttachment.validate_text_batch(batch)

    assert {:error, :draft_attachments_too_large} =
             DraftAttachment.validate_text_batch([attachment | batch])
  end

  test "accepts one mebibyte of retained text but refuses a larger batch" do
    attachment = {:buffer, "note.ex", "Buffer", String.duplicate("x", 32_768)}
    batch = List.duplicate(attachment, 32)

    assert :ok = DraftAttachment.validate_text_batch(batch)

    assert {:error, :draft_attachments_too_large} =
             DraftAttachment.validate_text_batch([attachment | batch])
  end
end
