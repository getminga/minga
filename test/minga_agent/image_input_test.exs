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

    test "refuses an image over 25 MB", %{dir: dir} do
      path = Path.join(dir, "big.png")
      File.write!(path, @png <> :binary.copy(<<0>>, ImageInput.max_raw_bytes()))
      size = ImageInput.max_raw_bytes() + byte_size(@png)
      max_raw = ImageInput.max_raw_bytes()
      assert ImageInput.read(path) == {:error, {:too_large, size, max_raw}}
    end

    test "accepts small magic-byte stubs up to the 3.5 MB prepared limit", %{dir: dir} do
      path = Path.join(dir, "limit.png")
      size = ImageInput.max_bytes()
      File.write!(path, [@png, :binary.copy(<<0>>, size - byte_size(@png))])

      assert {:ok, %{byte_size: ^size, resized?: false}} = ImageInput.capture_snapshot(path)
    end

    test "keeps small valid PNGs byte-for-byte unchanged", %{dir: dir} do
      raw = solid_png(240, 120)
      path = Path.join(dir, "small.png")
      File.write!(path, raw)

      assert {:ok,
              %{
                path: ^path,
                bytes: ^raw,
                media_type: "image/png",
                original_dimensions: {240, 120},
                prepared_dimensions: {240, 120},
                resized?: false
              }} = ImageInput.read(path)
    end

    test "downscales a 5120x2880 Retina PNG locally via read/1 and capture_snapshot/1", %{
      dir: dir
    } do
      raw = solid_png(5120, 2880)
      path = Path.join(dir, "retina.png")
      File.write!(path, raw)
      raw_size = byte_size(raw)

      for result <- [ImageInput.read(path), ImageInput.capture_snapshot(path)] do
        assert {:ok,
                %{
                  path: ^path,
                  media_type: "image/png",
                  byte_size: prep_size,
                  original_byte_size: ^raw_size,
                  original_dimensions: {5120, 2880},
                  prepared_dimensions: {1568, 882},
                  resized?: true
                } = image} = result

        assert prep_size <= ImageInput.max_bytes()
        assert ImageInput.dimensions(image.bytes) == {:ok, {1568, 882}}
      end
    end

    test "rejects a PNG decompression bomb via header dimension limits", %{dir: dir} do
      bomb = png_bomb(100_000, 100_000)
      path = Path.join(dir, "bomb.png")
      File.write!(path, bomb)

      assert {:error, {:unreadable, reason}} = ImageInput.read(path)
      assert reason =~ "limits"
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

    test "accepts exactly 25 MB raw stub when within dimension limit, and refuses 25 MB + 1 byte" do
      max_raw = ImageInput.max_raw_bytes()
      over = @png <> :binary.copy(<<0>>, max_raw - byte_size(@png) + 1)
      over_size = max_raw + 1
      assert ImageInput.from_bytes(over) == {:error, {:too_large, over_size, max_raw}}

      max_prepared = ImageInput.max_bytes()
      at_limit = @png <> :binary.copy(<<0>>, max_prepared - byte_size(@png))

      assert {:ok, %{byte_size: ^max_prepared, media_type: "image/png", resized?: false}} =
               ImageInput.from_bytes(at_limit)
    end

    test "downscales oversized raw PNG bytes and falls back to JPEG when PNG exceeds budget" do
      retina = solid_png(3456, 2234)

      assert {:ok,
              %{
                media_type: "image/png",
                original_dimensions: {3456, 2234},
                prepared_dimensions: {1568, 1014},
                resized?: true
              } = prepared_png} = ImageInput.from_bytes(retina, suggested_name: "retina.png")

      assert prepared_png.byte_size <= ImageInput.max_bytes()

      noisy = noisy_png(400, 300)

      assert {:ok,
              %{
                media_type: "image/jpeg",
                original_dimensions: {400, 300},
                prepared_dimensions: {400, 300},
                resized?: true
              } = prepared_jpg} =
               ImageInput.from_bytes(noisy, suggested_name: "photo.png", max_bytes: 200_000)

      assert prepared_jpg.byte_size <= 200_000
      assert {:ok, "image/jpeg"} = ImageInput.sniff(prepared_jpg.bytes)
    end

    test "refuses image when even compressed fallback exceeds prepared byte budget" do
      noisy = noisy_png(400, 300)

      assert {:error, {:too_large, actual, 200}} =
               ImageInput.from_bytes(noisy, suggested_name: "tiny-cap.png", max_bytes: 200)

      assert actual > 200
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

      assert ImageInput.raw_provenance_name("image.png", "clipboard") ==
               "image.png (clipboard image)"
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

  test "words refusals and attachment details the way the composer shows them" do
    assert ImageInput.refusal_message("shot.png", {:too_large, round(26.2 * 1024 * 1024)}) ==
             "Not attached: shot.png is 26.2 MB, the limit is 25 MB"

    assert ImageInput.refusal_message(
             "dense.png",
             {:too_large, trunc(4.1 * 1024 * 1024), ImageInput.max_bytes()}
           ) ==
             "Not attached: dense.png is 4.1 MB after downscaling, the limit is 3.5 MB"

    assert ImageInput.refusal_message("notes.bmp", :unsupported) ==
             "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"

    assert ImageInput.format_size(412 * 1024) == "412 KB"

    assert ImageInput.attachment_details(%{
             media_type: "image/png",
             byte_size: 412 * 1024,
             resized?: false
           }) == "PNG · 412 KB"

    assert ImageInput.attachment_details(%{
             media_type: "image/jpeg",
             byte_size: round(1.2 * 1024 * 1024),
             original_byte_size: round(8.4 * 1024 * 1024),
             original_dimensions: {5120, 2880},
             prepared_dimensions: {1568, 882},
             resized?: true
           }) == "JPEG · 1.2 MB (resized from 5120×2880, 8.4 MB)"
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

  # Builds a valid minimal RGB PNG with solid-row scanlines so large dimensions compress fast.
  defp solid_png(width, height) do
    row = <<0>> <> :binary.copy(<<40, 120, 200>>, width)
    encode_png_from_scanlines(width, height, :binary.copy(row, height))
  end

  defp noisy_png(width, height) do
    row_bytes = width * 3

    scanlines =
      for _y <- 0..(height - 1), into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    encode_png_from_scanlines(width, height, scanlines)
  end

  defp png_bomb(claimed_width, claimed_height) do
    valid = solid_png(16, 16)

    <<sig::binary-size(8), ihdr_len::32, "IHDR", _old_w::32, _old_h::32,
      rest_ihdr::binary-size(5), _old_crc::32, tail::binary>> = valid

    ihdr_body = <<"IHDR", claimed_width::32, claimed_height::32, rest_ihdr::binary>>
    crc = :erlang.crc32(ihdr_body)
    <<sig::binary, ihdr_len::32, ihdr_body::binary, crc::32, tail::binary>>
  end

  defp encode_png_from_scanlines(width, height, scanlines) do
    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end
end
