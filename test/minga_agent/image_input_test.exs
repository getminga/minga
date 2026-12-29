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

  describe "from_bytes/2" do
    test "admits PNG, JPEG, GIF, and WebP bytes and derives default names when suggested_name is empty" do
      gif = "GIF89a..."
      webp = "RIFF" <> <<1, 2, 3, 4>> <> "WEBPVP8 "

      for {bytes, expected_type, expected_name} <- [
            {@png, "image/png", "image.png"},
            {@jpeg, "image/jpeg", "image.jpg"},
            {gif, "image/gif", "image.gif"},
            {webp, "image/webp", "image.webp"}
          ] do
        assert {:ok,
                %{
                  path: ^expected_name,
                  media_type: ^expected_type,
                  bytes: ^bytes,
                  byte_size: size,
                  sha256: sha
                }} = ImageInput.from_bytes(bytes)

        assert size == byte_size(bytes)
        assert sha == :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      end
    end

    test "takes media_type from magic bytes instead of advisory media_type" do
      assert {:ok, %{path: "image.jpg", media_type: "image/jpeg"}} =
               ImageInput.from_bytes(@jpeg, media_type: "image/png")

      assert {:ok, %{path: "photo.png", media_type: "image/jpeg"}} =
               ImageInput.from_bytes(@jpeg, suggested_name: "photo.png", media_type: "image/png")
    end

    test "accepts exactly 5 MB and refuses 5 MB + 1 byte" do
      max = ImageInput.max_bytes()
      at_limit = @png <> :binary.copy(<<0>>, max - byte_size(@png))
      assert {:ok, %{byte_size: ^max, media_type: "image/png"}} = ImageInput.from_bytes(at_limit)

      over = at_limit <> <<0>>
      over_size = max + 1
      assert ImageInput.from_bytes(over) == {:error, {:too_large, over_size}}
    end

    test "refuses empty or unsupported bytes" do
      assert ImageInput.from_bytes(<<>>) == {:error, :unsupported}
      assert ImageInput.from_bytes("BM....") == {:error, :unsupported}

      assert ImageInput.from_bytes("not an image", media_type: "image/png") ==
               {:error, :unsupported}
    end
  end

  describe "raw_display_name/3 and raw_provenance_name/2" do
    test "sanitizes suggested names and falls back from bytes to advisory media_type to image" do
      assert ImageInput.raw_display_name("diagram.png", "", @png) == "diagram.png"
      assert ImageInput.raw_display_name("../../tmp/shot λ.png\r\n", "", @png) == "shot λ.png"
      assert ImageInput.raw_display_name("sub\\clip.jpg", "", @jpeg) == "clip.jpg"
      assert ImageInput.raw_display_name("   ", "", @png) == "image.png"
      assert ImageInput.raw_display_name("..", "", @jpeg) == "image.jpg"
      assert ImageInput.raw_display_name("", "image/webp", "not-image") == "image.webp"
      assert ImageInput.raw_display_name("", "image/bmp", "BM....") == "image"
    end

    test "formats provenance with source app or dropped image data fallback" do
      assert ImageInput.raw_provenance_name("image.png", "Firefox") == "image.png from Firefox"

      assert ImageInput.raw_provenance_name("image.png", "  Safari\n ") ==
               "image.png from Safari"

      assert ImageInput.raw_provenance_name("image.png", "") ==
               "image.png (dropped image data)"

      assert ImageInput.raw_provenance_name("image.png", "   \r\n ") ==
               "image.png (dropped image data)"
    end

    test "caps oversized suggested_name and source_label to 255 valid UTF-8 bytes" do
      long_ascii = String.duplicate("a", 300) <> ".png"
      capped_ascii = ImageInput.raw_display_name(long_ascii, "image/png", @png)
      assert byte_size(capped_ascii) == 255
      assert String.valid?(capped_ascii)

      {:ok, image} = ImageInput.from_bytes(@png, suggested_name: long_ascii)
      assert image.path == capped_ascii

      long_utf8 = String.duplicate("é", 200)
      capped_utf8 = ImageInput.raw_display_name(long_utf8, "image/png", @png)
      assert byte_size(capped_utf8) == 254
      assert String.valid?(capped_utf8)

      long_source = String.duplicate("🔥", 100)
      provenance = ImageInput.raw_provenance_name("image.png", long_source)
      assert String.starts_with?(provenance, "image.png from ")
      source_part = String.replace_prefix(provenance, "image.png from ", "")
      assert byte_size(source_part) == 252
      assert String.valid?(source_part)
    end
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
