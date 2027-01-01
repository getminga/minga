defmodule MingaAgent.FileMentionTest do
  use ExUnit.Case, async: true

  alias Minga.Project.Root
  alias MingaAgent.FileMention

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, root} = Root.directory(dir)
    %{root: root}
  end

  describe "resolve_prompt/3 without a workspace" do
    test "keeps prompts without file mentions unchanged" do
      assert FileMention.resolve_prompt("hello", nil, []) == {:ok, "hello"}
    end

    test "rejects relative file mentions instead of resolving them from cwd" do
      assert FileMention.resolve_prompt("review @README.md", nil, []) ==
               {:error, "Cannot resolve file mentions without an active directory workspace"}
    end
  end

  # ── Extraction ──────────────────────────────────────────────────────────────

  describe "extract_mentions/1" do
    test "extracts a single @mention at start of text" do
      mentions = FileMention.extract_mentions("@lib/foo.ex what does this do?")
      assert [%{path: "lib/foo.ex"}] = mentions
    end

    test "extracts multiple @mentions" do
      mentions = FileMention.extract_mentions("look at @a.ex and @b.ex")
      paths = Enum.map(mentions, & &1.path)
      assert paths == ["a.ex", "b.ex"]
    end

    test "returns empty list when no mentions" do
      assert [] = FileMention.extract_mentions("no mentions here")
    end

    test "does not match @ in the middle of a word" do
      assert [] = FileMention.extract_mentions("email@example.com")
    end

    test "extracts mention after newline" do
      mentions = FileMention.extract_mentions("first line\n@lib/bar.ex second line")
      assert [%{path: "lib/bar.ex"}] = mentions
    end

    test "extracts mention after tab" do
      mentions = FileMention.extract_mentions("\t@lib/bar.ex")
      assert [%{path: "lib/bar.ex"}] = mentions
    end

    test "records start and stop positions" do
      mentions = FileMention.extract_mentions("@lib/foo.ex rest")
      assert [%{start: 0, stop: 11}] = mentions
    end

    test "records grapheme-column positions after a zwj emoji" do
      mentions = FileMention.extract_mentions("👩‍💻 @lib/foo.ex rest")

      assert [mention] = mentions
      assert mention.path == "lib/foo.ex"
      assert mention.start == 2
      assert mention.stop == 13
      assert mention.start_col == 2
      assert mention.end_col == 13
      assert FileMention.mention_start_col(mention) == 2
      assert FileMention.mention_end_col(mention) == 13
    end

    test "mention column helpers prefer explicit mention fields" do
      mention = %{path: "lib/foo.ex", start: 99, stop: 199, start_col: 2, end_col: 13}

      assert FileMention.mention_start_col(mention) == 2
      assert FileMention.mention_end_col(mention) == 13
    end

    test "mention column helpers support legacy mention maps" do
      mention = %{path: "lib/foo.ex", start: 2, stop: 13}

      assert FileMention.mention_start_col(mention) == 2
      assert FileMention.mention_end_col(mention) == 13
    end

    test "ignores mentions inside inline backtick spans and extracts mentions after a closed span" do
      assert [] = FileMention.extract_mentions("`foo @lib/minga/buffer/author.ex bar`")
      assert [] = FileMention.extract_mentions("`@lib/minga/buffer/author.ex`")
      assert [] = FileMention.extract_mentions("``foo `@lib/minga/buffer/author.ex` bar``")

      assert [%{path: "lib/minga/buffer/author.ex"}] =
               FileMention.extract_mentions("`foo` @lib/minga/buffer/author.ex")
    end

    test "ignores mentions inside fenced code blocks and keeps mentions outside them" do
      text = """
      ```elixir
      @lib/minga/author.ex
      ```
      check @lib/minga/buffer/author.ex
      ~~~
      @lib/minga/other.ex
      ~~~
      """

      assert [%{path: "lib/minga/buffer/author.ex"}] = FileMention.extract_mentions(text)
      assert [] = FileMention.extract_mentions("```\n@lib/minga/author.ex")
    end

    test "should_trigger_at?/3 suppresses direct and spaced backtick spans and fenced code" do
      refute FileMention.should_trigger_at?("`", 0, 1)
      refute FileMention.should_trigger_at?("`foo ", 0, 5)
      assert FileMention.should_trigger_at?("`foo` ", 0, 6)
      refute FileMention.should_trigger_at?("```\nfoo ", 1, 4)
      assert FileMention.should_trigger_at?("```\nfoo\n```\n", 3, 0)
      assert FileMention.should_trigger_at?("check ", 0, 6)
      refute FileMention.should_trigger_at?("email", 0, 5)
    end

    test "mention_token_at_cursor/4 finds full unescaped mention bounds and skips code and escapes" do
      token = FileMention.mention_token_at_cursor("see @lib/minga/buffer/author.ex now", 0, 30)

      assert token == %{
               anchor_line: 0,
               anchor_col: 4,
               end_col: 31,
               prefix: "lib/minga/buffer/author.e",
               token: "lib/minga/buffer/author.ex"
             }

      assert FileMention.mention_token_at_cursor("see \\@lib/minga/buffer/author.ex", 0, 10) ==
               nil

      assert FileMention.mention_token_at_cursor("`foo @lib/minga/buffer/author.ex`", 0, 10) ==
               nil

      assert FileMention.mention_token_at_cursor("email@example.com", 0, 8) == nil
    end
  end

  describe "resolve_prompt/2 with literal code spans" do
    test "does not attempt to attach mentions inside backticks or fenced code", %{root: root} do
      text =
        "Explain `foo @lib/minga/author.ex bar` and `@missing.ex`\n```\n@also_missing.ex\n```"

      assert {:ok, ^text} = FileMention.resolve_prompt(text, root)
    end
  end

  # ── Resolution ──────────────────────────────────────────────────────────────

  describe "resolve_prompt/2" do
    test "returns text unchanged when no mentions", %{root: root} do
      assert {:ok, "hello world"} = FileMention.resolve_prompt("hello world", root)
    end

    test "prepends file content for a valid mention", %{tmp_dir: dir, root: root} do
      path = Path.join(dir, "test.ex")
      File.write!(path, "defmodule Test do\nend")

      {:ok, result} = FileMention.resolve_prompt("@test.ex explain this", root)
      assert result =~ "Contents of test.ex:"
      assert result =~ "defmodule Test do"
      assert result =~ "explain this"
    end

    test "handles multiple mentions", %{tmp_dir: dir, root: root} do
      File.write!(Path.join(dir, "a.ex"), "module_a")
      File.write!(Path.join(dir, "b.ex"), "module_b")

      {:ok, result} = FileMention.resolve_prompt("@a.ex @b.ex compare these", root)
      assert result =~ "Contents of a.ex:"
      assert result =~ "Contents of b.ex:"
      assert result =~ "module_a"
      assert result =~ "module_b"
      assert result =~ "compare these"
    end

    test "returns error for missing file", %{root: root} do
      assert {:error, msg} = FileMention.resolve_prompt("@nonexistent.ex read this", root)
      assert msg =~ "nonexistent.ex"
      assert msg =~ "file not found"
    end

    test "rejects absolute paths even when the file exists", %{tmp_dir: dir, root: root} do
      path = Path.join(dir, "absolute.ex")
      File.write!(path, "secret")

      assert {:error, msg} = FileMention.resolve_prompt("@#{path} read this", root)
      assert msg =~ "absolute paths are outside the active workspace"
    end

    test "rejects traversal outside the workspace", %{tmp_dir: dir, root: root} do
      outside = Path.join(Path.dirname(dir), "outside-#{System.unique_integer([:positive])}.txt")
      File.write!(outside, "secret")
      on_exit(fn -> File.rm(outside) end)

      assert {:error, msg} =
               FileMention.resolve_prompt("@../#{Path.basename(outside)} read this", root)

      assert msg =~ "path is outside the active workspace"
    end

    test "rejects symlinks whose canonical target escapes the workspace", %{
      tmp_dir: dir,
      root: root
    } do
      outside = Path.join(Path.dirname(dir), "secret-#{System.unique_integer([:positive])}.txt")
      link = Path.join(dir, "linked-secret.txt")
      File.write!(outside, "secret")
      File.ln_s!(outside, link)
      on_exit(fn -> File.rm(outside) end)

      assert {:error, msg} = FileMention.resolve_prompt("@linked-secret.txt read this", root)
      assert msg =~ "path is outside the active workspace"
    end

    test "returns error for binary file", %{tmp_dir: dir, root: root} do
      path = Path.join(dir, "binary.bin")
      File.write!(path, <<0, 1, 2, 255, 254, 253>>)

      assert {:error, msg} = FileMention.resolve_prompt("@binary.bin read this", root)
      assert msg =~ "binary file"
    end

    test "removes @mention from body text", %{tmp_dir: dir, root: root} do
      File.write!(Path.join(dir, "x.ex"), "content")

      {:ok, result} = FileMention.resolve_prompt("@x.ex explain", root)
      # The body should just say "explain", not "@x.ex explain"
      lines = String.split(result, "\n")
      last_line = Enum.at(lines, -1)
      assert last_line == "explain"
    end

    test "uses file extension for code fence language", %{tmp_dir: dir, root: root} do
      File.write!(Path.join(dir, "app.py"), "print('hello')")

      {:ok, result} = FileMention.resolve_prompt("@app.py what does this do?", root)
      assert result =~ "```py"
    end
  end

  # ── Image support ────────────────────────────────────────────────────────────

  describe "image_path?/1" do
    test "recognizes image extensions" do
      assert FileMention.image_path?("screenshot.png")
      assert FileMention.image_path?("photo.jpg")
      assert FileMention.image_path?("photo.jpeg")
      assert FileMention.image_path?("anim.gif")
      assert FileMention.image_path?("modern.webp")
    end

    test "case insensitive" do
      assert FileMention.image_path?("PHOTO.PNG")
      assert FileMention.image_path?("image.JPG")
    end

    test "rejects non-image extensions" do
      refute FileMention.image_path?("code.ex")
      refute FileMention.image_path?("readme.md")
      refute FileMention.image_path?("data.json")
    end
  end

  describe "resolve_prompt/2 with images" do
    setup do
      %{selection: MingaAgent.Test.ModelSelectionFixture.selection()}
    end

    test "returns captured image bytes on an image-capable route", %{
      tmp_dir: dir,
      root: root,
      selection: selection
    } do
      # Create a minimal 1x1 red PNG (67 bytes)
      png_data = create_minimal_png()
      path = Path.join(dir, "screenshot.png")
      File.write!(path, png_data)

      {:ok, parts} =
        FileMention.resolve_prompt("@screenshot.png what is this?", root,
          model_selection: selection
        )

      assert is_list(parts)
      assert Enum.count(parts) == 2

      [text_part, image_part] = parts
      assert text_part.type == :text
      assert text_part.text =~ "what is this?"

      assert image_part.type == :image
      assert image_part.media_type == "image/png"
      assert image_part.data == png_data
    end

    test "mixes text files and images as content parts", %{
      tmp_dir: dir,
      root: root,
      selection: selection
    } do
      File.write!(Path.join(dir, "code.ex"), "defmodule Foo do\nend")
      File.write!(Path.join(dir, "design.png"), create_minimal_png())

      {:ok, parts} =
        FileMention.resolve_prompt("@code.ex @design.png compare", root,
          model_selection: selection
        )

      assert is_list(parts)
      text_parts = Enum.filter(parts, &(&1.type == :text))
      image_parts = Enum.filter(parts, &(&1.type == :image))

      assert Enum.count(text_parts) == 1
      assert Enum.count(image_parts) == 1

      assert hd(text_parts).text =~ "defmodule Foo"
      assert hd(text_parts).text =~ "compare"
    end

    test "rejects oversized images", %{tmp_dir: dir, root: root, selection: selection} do
      # Create a sparse file that exceeds the 25 MB raw input limit
      path = Path.join(dir, "huge.png")

      :ok =
        File.open!(path, [:write, :binary], fn file ->
          :ok = IO.binwrite(file, create_minimal_png())
          {:ok, _offset} = :file.position(file, MingaAgent.ImageInput.max_raw_bytes())
          IO.binwrite(file, <<0>>)
        end)

      assert {:error, msg} =
               FileMention.resolve_prompt("@huge.png look", root, model_selection: selection)

      assert msg =~ "image too large"
    end

    test "returns error for missing image file", %{root: root, selection: selection} do
      assert {:error, msg} =
               FileMention.resolve_prompt("@missing.png look", root, model_selection: selection)

      assert msg =~ "file not found"
    end

    test "rejects image input when route capability is unknown", %{root: root} do
      assert {:error, message} = FileMention.resolve_prompt("@screenshot.png inspect", root)
      assert message =~ "does not explicitly support image input"
    end

    test "allows image input when an external provider declares images_supported?: true", %{
      tmp_dir: dir,
      root: root
    } do
      png_data = create_minimal_png()
      File.write!(Path.join(dir, "ext.png"), png_data)

      assert {:ok, [text_part, image_part]} =
               FileMention.resolve_prompt("@ext.png inspect", root,
                 model_selection: nil,
                 images_supported?: true
               )

      assert text_part.type == :text
      assert image_part.type == :image
      assert image_part.data == png_data
    end

    test "explicit model_selection without images overrides images_supported?: true", %{
      tmp_dir: dir,
      root: root
    } do
      File.write!(Path.join(dir, "ext.png"), create_minimal_png())

      no_image_selection =
        MingaAgent.Test.ModelSelectionFixture.selection(
          capabilities: %{tools: true, images: false, streaming: true}
        )

      assert {:error, message} =
               FileMention.resolve_prompt("@ext.png inspect", root,
                 model_selection: no_image_selection,
                 images_supported?: true
               )

      assert message =~ "does not explicitly support image input"
    end

    test "text-only mentions still return a string", %{tmp_dir: dir, root: root} do
      File.write!(Path.join(dir, "test.ex"), "code")

      {:ok, result} = FileMention.resolve_prompt("@test.ex explain", root)
      assert is_binary(result)
    end

    test "downscales oversized image mentions locally and logs resize provenance", %{
      tmp_dir: dir,
      root: root,
      selection: selection
    } do
      Minga.Events.subscribe(:log_message)
      on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

      raw_png = solid_png(3136, 1568)
      File.write!(Path.join(dir, "retina_mention_6522.png"), raw_png)

      {:ok, [text_part, image_part]} =
        FileMention.resolve_prompt("@retina_mention_6522.png inspect", root,
          model_selection: selection
        )

      assert text_part.text == "inspect"
      assert image_part.type == :image
      assert image_part.media_type == "image/png"
      assert MingaAgent.ImageInput.dimensions(image_part.data) == {:ok, {1568, 784}}

      assert_receive {:minga_event, :log_message,
                      %Minga.Events.LogMessageEvent{
                        level: :info,
                        text: "[agent/info] Attached @retina_mention_6522.png · PNG · " <> details
                      }}

      assert details =~ "(resized from 3136×1568"
    end
  end

  describe "code span block boundaries" do
    test "unmatched backtick in prose does not cross a blank line into a fenced code block" do
      text = "Here is an unmatched ` in prose.\n\n~~~\n# ` @README.md\n~~~"
      assert FileMention.extract_mentions(text) == []
      assert FileMention.extract_mentions(text, include_unclosed: true) == []
    end

    test "unmatched backtick in prose does not swallow an immediately following fenced block" do
      text = "Unmatched ` here\n```\n@README.md `\n```"
      assert FileMention.extract_mentions(text) == []
    end
  end

  # Helper to create a minimal valid PNG for testing
  defp create_minimal_png do
    # Minimal 1x1 red PNG
    <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 2,
      0, 0, 0, 144, 119, 83, 222, 0, 0, 0, 12, 73, 68, 65, 84, 8, 215, 99, 248, 207, 192, 0, 0, 0,
      3, 0, 1, 24, 216, 141, 110, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130>>
  end

  defp solid_png(width, height) do
    row = <<0>> <> :binary.copy(<<40, 120, 200>>, width)
    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(:binary.copy(row, height))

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
