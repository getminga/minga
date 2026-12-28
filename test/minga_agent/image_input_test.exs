defmodule MingaAgent.ImageInputTest do
  # Snapshot tests run the actual standalone file reader.
  use ExUnit.Case, async: false
  @moduletag timeout: 10_000

  alias MingaAgent.ImageInput

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>
  @jpeg <<0xFF, 0xD8, 0xFF, 0xE0, 0, 16>>

  @moduletag :tmp_dir

  setup %{tmp_dir: dir}, do: %{dir: dir}

  describe "read/1" do
    test "admits an image whose bytes match a supported format", %{dir: dir} do
      path = Path.join(dir, "shot.png")
      File.write!(path, @png)

      assert {:ok, %{path: ^path, media_type: "image/png", byte_size: 12, bytes: @png} = image} =
               ImageInput.read(path)

      assert image.sha256 == :crypto.hash(:sha256, @png) |> Base.encode16(case: :lower)
    end

    test "takes the media type from the bytes, not the name", %{dir: dir} do
      path = Path.join(dir, "photo.png")
      File.write!(path, @jpeg)
      assert {:ok, %{media_type: "image/jpeg"}} = ImageInput.read(path)
    end

    test "refuses a file whose bytes are not an image", %{dir: dir} do
      path = Path.join(dir, "fake.png")
      File.write!(path, "not an image")
      assert ImageInput.read(path) == {:error, :unsupported}
    end

    test "refuses a known image type Minga cannot send", %{dir: dir} do
      path = Path.join(dir, "notes.bmp")
      File.write!(path, "BM....")
      assert ImageInput.read(path) == {:error, :unsupported}
    end

    test "refuses an image over 5 MB", %{dir: dir} do
      path = Path.join(dir, "big.png")
      File.write!(path, @png <> :binary.copy(<<0>>, ImageInput.max_bytes()))
      size = ImageInput.max_bytes() + byte_size(@png)
      assert ImageInput.read(path) == {:error, {:too_large, size}}
    end

    test "accepts exactly the 5 MB limit", %{dir: dir} do
      path = Path.join(dir, "limit.png")
      size = ImageInput.max_bytes()
      File.write!(path, [@png, :binary.copy(<<0>>, size - byte_size(@png))])

      assert {:ok, %{byte_size: ^size}} = ImageInput.capture_snapshot(path)
    end

    test "refuses a directory with an image extension", %{dir: dir} do
      path = Path.join(dir, "folder.png")
      File.mkdir!(path)

      assert {:error, {:unreadable, "not a regular file (directory)"}} =
               ImageInput.capture_snapshot(path)
    end

    test "captures dropped files without following symbolic links", %{dir: dir} do
      image = Path.join(dir, "image.png")
      link = Path.join(dir, "linked.png")
      File.write!(image, @png)
      File.ln_s!(image, link)

      assert {:error, {:unreadable, "not a regular file (symbolic link)"}} =
               ImageInput.capture_snapshot(link)

      assert {:ok, %{bytes: @png}} = ImageInput.capture_snapshot(image)
    end

    test "opens the drop directory itself, not a linked directory", %{dir: dir} do
      capture = Path.join(dir, "capture")
      File.mkdir!(capture)
      File.write!(Path.join(capture, "image.png"), @png)

      link = Path.join(dir, "linked")
      File.ln_s!(capture, link)

      assert {:error, {:unreadable, _reason}} =
               ImageInput.capture_snapshot(Path.join(link, "image.png"))

      assert {:ok, %{bytes: @png}} = ImageInput.capture_snapshot(Path.join(capture, "image.png"))
    end

    test "reports a missing file", %{dir: dir} do
      assert ImageInput.read(Path.join(dir, "gone.png")) == {:error, :not_found}
    end
  end

  test "sniffs each supported format" do
    assert ImageInput.sniff(@png) == {:ok, "image/png"}
    assert ImageInput.sniff(@jpeg) == {:ok, "image/jpeg"}
    assert ImageInput.sniff("GIF89a...") == {:ok, "image/gif"}
    assert ImageInput.sniff("RIFF" <> <<1, 2, 3, 4>> <> "WEBPVP8 ") == {:ok, "image/webp"}
    assert ImageInput.sniff("BM") == :unknown
  end

  test "words refusals the way the composer shows them" do
    assert ImageInput.refusal_message("shot.png", {:too_large, round(7.2 * 1024 * 1024)}) ==
             "Not attached: shot.png is 7.2 MB, the limit is 5 MB"

    assert ImageInput.refusal_message("notes.bmp", :unsupported) ==
             "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"

    assert ImageInput.format_size(412 * 1024) == "412 KB"
  end

  describe "parse_paths/1" do
    test "reads plain, quoted, escaped and file:// paths separated by spaces or newlines" do
      text =
        "/Users/me/a.png '/Users/me/My Shots/b.jpg'\n/Users/me/c\\ d.gif file:///Users/me/e%20f.webp"

      assert ImageInput.parse_paths(text) ==
               {:ok,
                [
                  "/Users/me/a.png",
                  "/Users/me/My Shots/b.jpg",
                  "/Users/me/c d.gif",
                  "/Users/me/e f.webp"
                ]}
    end

    test "counts a known but unsupported image type as an image path" do
      assert ImageInput.parse_paths("/Users/me/diagram.heic") == {:ok, ["/Users/me/diagram.heic"]}
    end

    test "leaves a paste with any other path or word as text" do
      assert ImageInput.parse_paths("/Users/me/a.png /Users/me/notes.txt") == :not_paths
      assert ImageInput.parse_paths("look at /Users/me/a.png") == :not_paths
      assert ImageInput.parse_paths("a.png") == :not_paths
      assert ImageInput.parse_paths("'/Users/me/a.png") == :not_paths
      assert ImageInput.parse_paths("   ") == :not_paths
    end
  end
end
