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

  @tag :tmp_dir
  test "read_text_file/1 accepts eligible UTF-8 text and refuses empty, binary, oversized, missing, and directory paths",
       %{tmp_dir: dir} do
    valid = Path.join(dir, "notes.md")
    File.write!(valid, "Hello world\n")

    assert {:ok, {:file, ^valid, "notes.md", "Hello world\n"}} =
             DraftAttachment.read_text_file(valid)

    empty = Path.join(dir, "empty.txt")
    File.write!(empty, "")
    assert {:error, :empty} = DraftAttachment.read_text_file(empty)

    nul = Path.join(dir, "binary.dat")
    File.write!(nul, <<1, 2, 0, 3>>)
    assert {:error, :binary} = DraftAttachment.read_text_file(nul)

    bad_utf8 = Path.join(dir, "latin1.txt")
    File.write!(bad_utf8, <<0xFF, 0xFE, 0xFD>>)
    assert {:error, :binary} = DraftAttachment.read_text_file(bad_utf8)

    big = Path.join(dir, "big.log")
    File.write!(big, String.duplicate("a", DraftAttachment.max_bytes() + 1))

    assert {:error, {:too_large, size, limit}} = DraftAttachment.read_text_file(big)
    assert size == DraftAttachment.max_bytes() + 1
    assert limit == DraftAttachment.max_bytes()
    assert DraftAttachment.text_file_refusal_reason({:too_large, size, limit}) =~ "32 KiB"

    missing = Path.join(dir, "missing.txt")
    assert {:error, :not_found} = DraftAttachment.read_text_file(missing)

    assert {:error, :directory} = DraftAttachment.read_text_file(dir)

    symlink = Path.join(dir, "link-to-notes.md")
    File.ln_s!(valid, symlink)

    assert {:error, {:unreadable, reason}} = DraftAttachment.read_text_file(symlink)
    assert reason == "symbolic links cannot be attached"
    refute String.contains?(reason, "{")
  end
end
