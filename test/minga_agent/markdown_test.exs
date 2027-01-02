defmodule MingaAgent.MarkdownTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Markdown

  describe "parse/1" do
    test "parses plain text" do
      result = Markdown.parse("Hello world")
      assert [{[{"Hello world", :plain}], :text}] = result
    end

    test "parses empty string" do
      result = Markdown.parse("")
      assert [{[{"", :plain}], :empty}] = result
    end

    test "parses bold text with **" do
      result = Markdown.parse("Hello **world**")
      assert [{segments, :text}] = result
      assert [{"Hello ", :plain}, {"world", :bold}] = segments
    end

    test "parses bold text with __" do
      result = Markdown.parse("Hello __world__")
      assert [{segments, :text}] = result
      assert [{"Hello ", :plain}, {"world", :bold}] = segments
    end

    test "parses italic text with *" do
      result = Markdown.parse("Hello *world*")
      assert [{segments, :text}] = result
      assert [{"Hello ", :plain}, {"world", :italic}] = segments
    end

    test "parses inline code" do
      result = Markdown.parse("Use `mix compile` here")
      assert [{segments, :text}] = result
      assert [{"Use ", :plain}, {"mix compile", :code}, {" here", :plain}] = segments
    end

    test "parses links" do
      result = Markdown.parse("Read [the docs](https://example.com/docs) today")
      assert [{segments, :text}] = result

      assert [
               {"Read ", :plain},
               {"the docs", {:link, "https://example.com/docs"}},
               {" today", :plain}
             ] = segments
    end

    test "keeps malformed links as plain text" do
      result = Markdown.parse("Read [the docs](")
      assert [{segments, :text}] = result
      assert [{"Read [the docs](", :plain}] = segments
    end

    test "does not merge bracket text before a later link" do
      result = Markdown.parse("See [draft] and [docs](https://example.com)")
      assert [{segments, :text}] = result

      assert [
               {"See [draft] and ", :plain},
               {"docs", {:link, "https://example.com"}}
             ] = segments
    end

    test "renders unsafe link schemes as plain text" do
      result = Markdown.parse("Open [local file](file:///etc/passwd) now")
      assert [{segments, :text}] = result
      assert [{"Open local file now", :plain}] = segments
    end

    test "parses uppercase safe link schemes" do
      result = Markdown.parse("Read [docs](HTTPS://example.com/docs)")
      assert [{segments, :text}] = result
      assert [{"Read ", :plain}, {"docs", {:link, "HTTPS://example.com/docs"}}] = segments
    end

    test "parses mailto links" do
      result = Markdown.parse("Email [support](mailto:support@example.com)")
      assert [{segments, :text}] = result
      assert [{"Email ", :plain}, {"support", {:link, "mailto:support@example.com"}}] = segments
    end

    test "requires hosts for http links and paths for mailto links" do
      assert [{[{"Broken link", :plain}], :text}] = Markdown.parse("[Broken link](https://)")
      assert [{[{"Empty mail", :plain}], :text}] = Markdown.parse("[Empty mail](mailto:)")
    end

    test "rejects malformed urls with whitespace or invalid host characters" do
      assert [{[{"Bad host", :plain}], :text}] =
               Markdown.parse("[Bad host](https://exa mple.com)")

      assert [{[{"Bad chars", :plain}], :text}] =
               Markdown.parse("[Bad chars](https://exa[mple.com)")

      assert [{[{"Bad escape", :plain}], :text}] = Markdown.parse("[Bad escape](https://%zz)")
      assert [{[{"Bad mail", :plain}], :text}] = Markdown.parse("[Bad mail](mailto:foo bar)")
    end

    test "preserves links inside blockquotes" do
      result = Markdown.parse("> See [docs](https://example.com)")
      assert [{segments, :blockquote}] = result

      assert [
               {"│ See ", :blockquote},
               {"docs", {:link, "https://example.com"}}
             ] = segments
    end

    test "parses H1 header" do
      result = Markdown.parse("# Title")
      assert [{[{"Title", :header1}], :header}] = result
    end

    test "parses H2 header" do
      result = Markdown.parse("## Subtitle")
      assert [{[{"Subtitle", :header2}], :header}] = result
    end

    test "parses H3 header" do
      result = Markdown.parse("### Section")
      assert [{[{"Section", :header3}], :header}] = result
    end

    test "parses inline links and code inside headings" do
      result =
        Markdown.parse(
          "### 2. [minga#6015](https://github.com/getminga/minga/pull/6015) (`46774d1d7`)"
        )

      assert [
               {[
                  {"2. ", :header3},
                  {"minga#6015", {:bold_link, "https://github.com/getminga/minga/pull/6015"}},
                  {" (", :header3},
                  {"46774d1d7", :bold_code},
                  {")", :header3}
                ], :header}
             ] = result
    end

    test "parses unordered list items with -" do
      result = Markdown.parse("- First item")
      assert [{segments, :list_item}] = result
      assert [{"  • First item", :plain}] = segments
    end

    test "parses unordered list items with *" do
      result = Markdown.parse("* Second item")
      assert [{segments, :list_item}] = result
      assert [{"  • Second item", :plain}] = segments
    end

    test "parses blockquotes" do
      result = Markdown.parse("> Some quote")
      assert [{_segments, :blockquote}] = result
    end

    test "parses blockquotes without a space after the marker" do
      result = Markdown.parse(">Some quote")
      assert [{[{"│ Some quote", :blockquote}], :blockquote}] = result
    end

    test "parses horizontal rules" do
      for rule <- ["---", "***", "___"] do
        result = Markdown.parse(rule)
        assert [{[{_, :rule}], :rule}] = result
      end
    end

    test "parses fenced code blocks" do
      text = """
      ```elixir
      def hello, do: :world
      ```\
      """

      result = Markdown.parse(text)

      assert [
               {[{"┌─ elixir ", :code_block}, {"─", :code_block}], {:code_header, "elixir"}},
               {[{"def hello, do: :world", {:code_content, "elixir"}}], :code},
               {[{"└", :code_block}, {"─", :code_block}], :code}
             ] = result
    end

    test "parses code blocks without language tag" do
      text = """
      ```
      some code
      ```\
      """

      result = Markdown.parse(text)

      assert [
               {[{"┌─ code ", :code_block}, {"─", :code_block}], {:code_header, ""}},
               {[{"some code", {:code_content, ""}}], :code},
               {[{"└", :code_block}, {"─", :code_block}], :code}
             ] = result
    end

    test "handles unclosed code block gracefully" do
      text = "```elixir\ndef hello, do: :world"
      result = Markdown.parse(text)
      # Should not crash, just treat remaining lines as code
      assert Enum.count(result) == 2
    end

    test "parses indented code blocks outside lists" do
      text = "    def hello\n    :world"
      result = Markdown.parse(text)

      assert [
               {[{"def hello", {:code_content, ""}}], :code},
               {[{":world", {:code_content, ""}}], :code}
             ] = result
    end

    test "keeps four-space bullet continuations as prose" do
      text = "- item\n    wrapped continuation\n    second continuation"
      result = Markdown.parse(text)

      assert [
               {[{"  • item", :plain}], :list_item},
               {[{"    wrapped continuation", :plain}], :text},
               {[{"    second continuation", :plain}], :text}
             ] = result
    end

    test "blank line ends list continuation before indented code" do
      text = "- item\n\n    code"
      result = Markdown.parse(text)

      assert [
               {[{"  • item", :plain}], :list_item},
               {[{"", :plain}], :empty},
               {[{"code", {:code_content, ""}}], :code}
             ] = result
    end

    test "parses multiple paragraphs" do
      text = "First line\n\nSecond line"
      result = Markdown.parse(text)
      assert Enum.count(result) == 3
    end

    test "handles mixed formatting in one line" do
      result =
        Markdown.parse("This is **bold** and *italic* and `code` and [link](https://example.com)")

      assert [{segments, :text}] = result

      assert [
               {"This is ", :plain},
               {"bold", :bold},
               {" and ", :plain},
               {"italic", :italic},
               {" and ", :plain},
               {"code", :code},
               {" and ", :plain},
               {"link", {:link, "https://example.com"}}
             ] = segments
    end

    test "handles unclosed bold gracefully" do
      result = Markdown.parse("Hello **world")
      assert [{segments, :text}] = result
      # Should not crash; the plain regex consumes the whole string
      assert [{"Hello **world", :plain}] = segments
    end

    test "handles unclosed inline code gracefully" do
      result = Markdown.parse("Hello `world")
      assert [{segments, :text}] = result
      # Should not crash; the plain regex consumes the whole string
      assert [{"Hello `world", :plain}] = segments
    end

    test "parses nested unordered list items with increasing indentation" do
      text = "- Top\n  - Middle\n    - Deep"
      result = Markdown.parse(text)

      assert [
               {[{"  • Top", :plain}], :list_item},
               {[{"    • Middle", :plain}], :list_item},
               {[{"      • Deep", :plain}], :list_item}
             ] = result
    end

    test "preserves inline formatting in nested list items" do
      text = "  - Item with **bold** text"
      result = Markdown.parse(text)
      assert [{segments, :list_item}] = result
      assert [{"    • Item with ", :plain}, {"bold", :bold}, {" text", :plain}] = segments
    end

    test "nested numbered list items get indentation" do
      text = "1. First\n  2. Second"
      result = Markdown.parse(text)

      assert [
               {[{"  1. First", :plain}], :list_item},
               {[{"    2. Second", :plain}], :list_item}
             ] = result
    end

    test "deeply nested list items (4+ levels)" do
      text = "      - Very deep item"
      result = Markdown.parse(text)
      assert [{[{"        • Very deep item", :plain}], :list_item}] = result
    end
  end

  describe "parse_inline/1" do
    test "returns plain for empty string" do
      assert [] = Markdown.parse_inline("")
    end

    test "merges adjacent plain segments" do
      result = Markdown.parse_inline("hello world")
      assert [{"hello world", :plain}] = result
    end

    test "handles emoji and unicode" do
      result = Markdown.parse_inline("Hello 🌍 world")
      assert [{"Hello 🌍 world", :plain}] = result
    end

    test "an underscore inside a word is part of the word, not emphasis" do
      for text <- [
            "A 429 with usage_limit_reached is its own case.",
            "Call Minga.Buffer.apply_edit or insert_text here",
            "snake__case__name and file_name.ex",
            "ünï_cödé_näme and v2_final_3"
          ] do
        assert Markdown.parse_inline(text) == [{text, :plain}]
      end
    end

    test "underscores around a word or a phrase still mark emphasis" do
      assert Markdown.parse_inline("this is _really_ slow") ==
               [{"this is ", :plain}, {"really", :italic}, {" slow", :plain}]

      assert Markdown.parse_inline("__never__ call it") ==
               [{"never", :bold}, {" call it", :plain}]

      assert Markdown.parse_inline("(_two words_)") ==
               [{"(", :plain}, {"two words", :italic}, {")", :plain}]

      # The span closes at the end of a word, so a name inside it keeps its underscores.
      assert Markdown.parse_inline("see _usage_limit_reached_ here") ==
               [{"see ", :plain}, {"usage_limit_reached", :italic}, {" here", :plain}]
    end

    test "bytes that are not text do not stop the parse" do
      assert [{text, :plain}] =
               Markdown.parse_inline("caf" <> <<0xE9>> <> "_name and " <> <<0xE9>> <> " _x")

      assert String.valid?(text)
      assert text =~ "_name and"
    end

    test "a long line of names that start with an underscore is searched once, not once for each name" do
      line = String.duplicate(" _ab", 50_000)

      {micros, segments} = :timer.tc(fn -> Markdown.parse_inline(line) end)

      assert segments == [{line, :plain}]
      # One search of the line takes a few milliseconds. One search for each name took minutes.
      assert micros < 5_000_000
    end

    test "an opening mark with no closing mark leaves later code, bold and links as they are" do
      assert Markdown.parse_inline("_open then `a_b`, **bold** and __also open") == [
               {"_open then ", :plain},
               {"a_b", :code},
               {", ", :plain},
               {"bold", :bold},
               {" and __also open", :plain}
             ]
    end

    test "an underscore that opens nothing stays as typed" do
      assert Markdown.parse_inline("_private and _other") == [{"_private and _other", :plain}]
      assert Markdown.parse_inline("a _ b") == [{"a _ b", :plain}]
    end

    test "parses inline code nested inside bold spans" do
      assert Markdown.parse_inline("**`SPC a S h`**") == [{"SPC a S h", :bold_code}]

      assert Markdown.parse_inline("**Press `SPC a S h` now**") == [
               {"Press ", :bold},
               {"SPC a S h", :bold_code},
               {" now", :bold}
             ]

      assert Markdown.parse_inline("Try **`a` and `b`** here") == [
               {"Try ", :plain},
               {"a", :bold_code},
               {" and ", :bold},
               {"b", :bold_code},
               {" here", :plain}
             ]
    end

    test "keeps an unclosed backtick inside bold text as bold literal text" do
      assert Markdown.parse_inline("**foo `bar**") == [{"foo `bar", :bold}]
    end

    test "does not truncate bold spans when inline code contains **" do
      assert Markdown.parse_inline("**`src/**/*.ex`**") == [{"src/**/*.ex", :bold_code}]

      assert Markdown.parse_inline("Match **`a**b` and `c`** here") == [
               {"Match ", :plain},
               {"a**b", :bold_code},
               {" and ", :bold},
               {"c", :bold_code},
               {" here", :plain}
             ]
    end

    test "parses links nested inside bold and italic spans and formatted link labels" do
      assert Markdown.parse_inline(
               "**[minga#6015](https://github.com/getminga/minga/pull/6015)**"
             ) ==
               [{"minga#6015", {:bold_link, "https://github.com/getminga/minga/pull/6015"}}]

      assert Markdown.parse_inline(
               "**2. [minga#6015](https://github.com/getminga/minga/pull/6015) (`46774d1d7`)**"
             ) == [
               {"2. ", :bold},
               {"minga#6015", {:bold_link, "https://github.com/getminga/minga/pull/6015"}},
               {" (", :bold},
               {"46774d1d7", :bold_code},
               {")", :bold}
             ]

      assert Markdown.parse_inline("**[unsafe](file:///etc/passwd)** and **[draft]**") == [
               {"unsafe", :bold},
               {" and ", :plain},
               {"[draft]", :bold}
             ]

      assert Markdown.parse_inline("*See [docs](https://example.com/docs)*") == [
               {"See ", :italic},
               {"docs", {:link, "https://example.com/docs"}}
             ]

      assert Markdown.parse_inline(
               "[**minga#6015**](https://github.com/getminga/minga/pull/6015)"
             ) ==
               [{"minga#6015", {:bold_link, "https://github.com/getminga/minga/pull/6015"}}]

      assert Markdown.parse_inline("[`protocol.ex`](https://example.com/protocol.ex)") ==
               [{"protocol.ex", {:code_link, "https://example.com/protocol.ex"}}]

      assert Markdown.parse_inline("**[`protocol.ex`](https://example.com/protocol.ex)**") ==
               [{"protocol.ex", {:code_link, "https://example.com/protocol.ex"}}]

      assert Markdown.parse_inline("[`items[0]`](https://example.com/items)") ==
               [{"items[0]", {:code_link, "https://example.com/items"}}]

      assert Markdown.parse_inline("**[`items[0]`](https://example.com/items)**") ==
               [{"items[0]", {:code_link, "https://example.com/items"}}]

      assert Markdown.parse_inline("*[glob docs](https://example.com/search?q=*.ex)*") ==
               [{"glob docs", {:link, "https://example.com/search?q=*.ex"}}]

      assert Markdown.parse_inline("**[glob docs](https://example.com/search?q=a**b)**") ==
               [{"glob docs", {:bold_link, "https://example.com/search?q=a**b"}}]

      assert [%{kind: :heading, level: 3, text: "Deep Heading"}] =
               Markdown.parse_blocks("#### Deep Heading")
    end

    test "keeps an unclosed bracket before a real link as plain text instead of swallowing it" do
      assert Markdown.parse_inline(
               "See [TODO: check [minga#6015](https://github.com/getminga/minga/pull/6015)"
             ) == [
               {"See [TODO: check ", :plain},
               {"minga#6015", {:link, "https://github.com/getminga/minga/pull/6015"}}
             ]

      assert Markdown.parse_inline(
               "**[draft [minga#6015](https://github.com/getminga/minga/pull/6015)**"
             ) == [
               {"[draft ", :bold},
               {"minga#6015", {:bold_link, "https://github.com/getminga/minga/pull/6015"}}
             ]
    end

    test "stays linear on thousands of malformed link delimiters at top level, bold, and italic" do
      cases = [
        String.duplicate("[", 20_000),
        String.duplicate("[", 20_000) <> "]",
        String.duplicate("[a](", 20_000),
        String.duplicate("[`", 20_000),
        "**" <> String.duplicate("[", 20_000) <> "**",
        "**" <> String.duplicate("[a](", 20_000) <> "**",
        "*" <> String.duplicate("[", 20_000) <> "*",
        "*" <> String.duplicate("[a](", 20_000) <> "*"
      ]

      for input <- cases do
        {micros, segments} = :timer.tc(fn -> Markdown.parse_inline(input) end)
        assert micros < 1_000_000, "took #{micros}us for malformed link input"
        assert is_list(segments) and segments != []
      end
    end
  end

  describe "extract_code_blocks/1" do
    test "extracts a single code block" do
      md = """
      Some text before.

      ```elixir
      def hello, do: :world
      ```

      Some text after.
      """

      blocks = Markdown.extract_code_blocks(md)
      assert [%{language: "elixir", content: "def hello, do: :world"}] = blocks
    end

    test "extracts multiple code blocks" do
      md = """
      First block:

      ```python
      print("hello")
      ```

      Second block:

      ```bash
      echo hi
      ```
      """

      blocks = Markdown.extract_code_blocks(md)
      assert Enum.count(blocks) == 2
      assert Enum.at(blocks, 0).language == "python"
      assert Enum.at(blocks, 0).content == "print(\"hello\")"
      assert Enum.at(blocks, 1).language == "bash"
      assert Enum.at(blocks, 1).content == "echo hi"
    end

    test "handles code block without language" do
      md = "```\nsome code\n```"
      blocks = Markdown.extract_code_blocks(md)
      assert [%{language: "", content: "some code"}] = blocks
    end

    test "returns empty list when no code blocks" do
      assert Markdown.extract_code_blocks("just text") == []
    end

    test "handles multi-line code blocks" do
      md = "```ruby\nline1\nline2\nline3\n```"
      blocks = Markdown.extract_code_blocks(md)
      assert [%{content: "line1\nline2\nline3"}] = blocks
    end

    test "handles unclosed code block" do
      md = "```\nunclosed content"
      assert Markdown.extract_code_blocks(md) == []
    end
  end

  describe "parse_blocks/1" do
    test "parses paragraphs and headings without markdown markers" do
      assert [
               %{kind: :heading, level: 1, text: "Title"},
               %{kind: :paragraph, lines: ["Hello `code`"]}
             ] = Markdown.parse_blocks("# Title\nHello `code`")
    end

    test "parses complete fenced code blocks without decorative rails" do
      blocks = Markdown.parse_blocks("Use this:\n```elixir\ndef hello do\n  :world\nend\n```")

      assert [%{kind: :paragraph}, %{kind: :code_block} = code] = blocks
      assert code.language == "elixir"
      assert code.complete? == true
      assert code.lines == ["def hello do", "  :world", "end"]
      refute Enum.any?(code.lines, &String.contains?(&1, "┌"))
      refute Enum.any?(code.lines, &String.contains?(&1, "└"))
    end

    test "keeps blank lines inside fenced code blocks" do
      assert [%{kind: :code_block, lines: ["one", "", "two"]}] =
               Markdown.parse_blocks("```\none\n\ntwo\n```")
    end

    test "preserves nested list indentation" do
      assert [
               %{kind: :list_item, indent: 0, text: "Top"},
               %{kind: :list_item, indent: 1, text: "Middle"},
               %{kind: :list_item, indent: 2, text: "Deep"}
             ] = Markdown.parse_blocks("- Top\n  - Middle\n    - Deep")
    end

    test "parses standalone indented code blocks in semantic blocks" do
      assert [%{kind: :code_block, language: "", complete?: true, lines: ["def hello", ":world"]}] =
               Markdown.parse_blocks("    def hello\n    :world")
    end

    test "indented code keeps internal blank runs but leaves trailing runs to the spacer parser" do
      blanks = ["", " \t" | List.duplicate("", 256)]
      inside = Enum.join(["    one" | blanks] ++ ["    two"], "\n")
      expected = ["one" | blanks] ++ ["two"]
      assert [%{kind: :code_block, lines: ^expected}] = Markdown.parse_blocks(inside)

      assert [
               %{kind: :code_block, lines: ["one"]},
               %{kind: :spacer, height: 2},
               %{kind: :list_item, indent: 2, text: "nested"}
             ] = Markdown.parse_blocks("    one\n\n \t\n    - nested")

      assert [%{kind: :code_block, lines: ["one"]}, %{kind: :spacer, height: 2}] =
               Markdown.parse_blocks("    one\n\n \t")
    end

    test "code paths use rendered block source positions and match infer_target_path/2" do
      text = """
      Update `lib/earlier.ex` then `lib/first.ex`lib/not_a_match.ex`
          indented
      ```text `lib/opening.ex`
      first fenced block
      ``` `lib/closing.ex`
      Ignore `lib/cross_line.
      ex`
      ```text
      second fenced block
      ```
      After both fences: `lib/fallback.ex`
      """

      blocks = Markdown.parse_blocks(text)
      paths = for %{kind: :code_block, target_path: path} <- blocks, do: path

      assert paths == ["lib/first.ex", "lib/first.ex", "lib/closing.ex"]
      assert paths == Enum.map(0..2, &Markdown.infer_target_path(text, &1))
    end

    test "mixed indented and fenced blocks resolve each card's own preceding path" do
      text = """
      Update `lib/a.ex`:

          indented = :a

      Update `lib/b.ex`:
      ```elixir
      fenced = :b
      ```
      """

      paths = for %{kind: :code_block, target_path: path} <- Markdown.parse_blocks(text), do: path
      assert paths == ["lib/a.ex", "lib/b.ex"]
      assert paths == Enum.map(0..1, &Markdown.infer_target_path(text, &1))
    end

    test "raw fence markers inside indented code do not shift later block paths" do
      text = """
          ``` `lib/indented.ex`
          ```
      ```
      `lib/body.ex`
      """

      assert [
               %{kind: :code_block, complete?: true, target_path: first},
               %{kind: :code_block, complete?: false, target_path: second}
             ] = Markdown.parse_blocks(text)

      assert [first, second] == [nil, "lib/indented.ex"]
      assert [first, second] == Enum.map(0..1, &Markdown.infer_target_path(text, &1))
    end

    test "keeps four-space list continuations as semantic prose" do
      assert [
               %{kind: :list_item, text: "item"},
               %{kind: :paragraph, lines: ["    wrapped continuation", "    second continuation"]}
             ] =
               Markdown.parse_blocks("- item\n    wrapped continuation\n    second continuation")
    end

    test "blank line ends semantic list continuation before indented code" do
      assert [
               %{kind: :list_item, text: "item"},
               %{kind: :spacer},
               %{kind: :code_block, lines: ["code"]}
             ] = Markdown.parse_blocks("- item\n\n    code")
    end

    test "unindented paragraph after list does not keep later indented code in the list" do
      assert [
               %{kind: :list_item, text: "item"},
               %{kind: :paragraph, lines: ["  continued", "outside list", "  still outside"]},
               %{kind: :code_block, lines: ["code"]}
             ] =
               Markdown.parse_blocks(
                 "- item\n  continued\noutside list\n  still outside\n    code"
               )
    end

    test "marks unclosed fenced code blocks incomplete for streaming" do
      assert [%{kind: :code_block, complete?: false, lines: ["IO.puts(:hi)"]}] =
               Markdown.parse_blocks("```elixir\nIO.puts(:hi)")
    end
  end

  describe "bare and angle-bracket URL autolinks" do
    test "autolinks bare http and https URLs in prose and list items" do
      line =
        "- **minga**: https://github.com/getminga/minga/pull/6262 (`feat/external-provider-images`)"

      assert [{segments, :list_item}] = Markdown.parse(line)

      assert Enum.member?(
               segments,
               {"https://github.com/getminga/minga/pull/6262",
                {:link, "https://github.com/getminga/minga/pull/6262"}}
             )

      assert Enum.member?(segments, {"feat/external-provider-images", :code})
    end

    test "trims trailing sentence punctuation and unmatched closing delimiters while preserving balanced parens" do
      assert [
               {"See ", :plain},
               {"https://example.com/a", {:link, "https://example.com/a"}},
               {", (", :plain},
               {"https://example.com/b", {:link, "https://example.com/b"}},
               {"), and ", :plain},
               {"https://en.wikipedia.org/wiki/Elixir_(programming_language)",
                {:link, "https://en.wikipedia.org/wiki/Elixir_(programming_language)"}},
               {".", :plain}
             ] =
               Markdown.parse_inline(
                 "See https://example.com/a, (https://example.com/b), and https://en.wikipedia.org/wiki/Elixir_(programming_language)."
               )
    end

    test "keeps underscores inside bare URLs intact instead of splitting into italics" do
      assert [
               {"https://example.com/_foo_bar_", {:link, "https://example.com/_foo_bar_"}}
             ] = Markdown.parse_inline("https://example.com/_foo_bar_")
    end

    test "parses angle-bracket autolinks and bold or italic bare URLs" do
      assert [
               {"Docs: ", :plain},
               {"https://example.com/docs", {:link, "https://example.com/docs"}},
               {" or ", :plain},
               {"mailto:hi@example.com", {:link, "mailto:hi@example.com"}}
             ] =
               Markdown.parse_inline(
                 "Docs: <https://example.com/docs> or <mailto:hi@example.com>"
               )

      assert [{"https://example.com/bold", {:bold_link, "https://example.com/bold"}}] =
               Markdown.parse_inline("**https://example.com/bold**")

      assert [{"https://example.com/italic", {:link, "https://example.com/italic"}}] =
               Markdown.parse_inline("*https://example.com/italic*")

      assert [
               {"Read ", :bold},
               {"https://example.com/docs", {:bold_link, "https://example.com/docs"}}
             ] = Markdown.parse_inline("__Read https://example.com/docs__")

      assert [
               {"Read ", :italic},
               {"https://example.com/docs", {:link, "https://example.com/docs"}}
             ] = Markdown.parse_inline("_Read <https://example.com/docs>_")

      assert [
               {"see ", :italic},
               {"https://example.com/a_b", {:link, "https://example.com/a_b"}}
             ] = Markdown.parse_inline("_see https://example.com/a_b_")
    end

    test "does not autolink inline code, word-attached URLs, or malformed URLs" do
      assert [{"https://example.com", :code}] = Markdown.parse_inline("`https://example.com`")

      assert [{"foohttps://example.com", :plain}] =
               Markdown.parse_inline("foohttps://example.com")

      assert [{"https:// and https://%zz", :plain}] =
               Markdown.parse_inline("https:// and https://%zz")
    end

    test "keeps inline code inside italic spans as code instead of autolinking" do
      assert [
               {"see ", :italic},
               {"https://example.com", :code},
               {" and ", :italic},
               {"<https://example.com>", :code},
               {" here", :italic}
             ] =
               Markdown.parse_inline(
                 "*see `https://example.com` and `<https://example.com>` here*"
               )
    end

    test "still autolinks after an unclosed bracket inside bold and italic spans" do
      assert [
               {"[WIP ", :bold},
               {"https://example.com", {:bold_link, "https://example.com"}}
             ] = Markdown.parse_inline("**[WIP https://example.com**")

      assert [
               {"[WIP ", :italic},
               {"https://example.com", {:link, "https://example.com"}}
             ] = Markdown.parse_inline("*[WIP https://example.com*")
    end

    test "stays linear on adversarial trailing brackets and angle brackets" do
      for input <- [
            "https://example.com/" <> String.duplicate(")", 20_000),
            "https://example.com/" <> String.duplicate("]", 20_000),
            String.duplicate("<", 20_000) <> "a"
          ] do
        {micros, _segments} = :timer.tc(fn -> Markdown.parse_inline(input) end)
        assert micros < 500_000, "took #{micros}us for adversarial autolink input"
      end
    end
  end

  describe "parse_blocks/1 tables" do
    test "parses a GFM pipe table from ticket #6513" do
      text = """
      | Situation | What to show |
      | --- | --- |
      | Local | Show **bold** and `inline code`. |
      | Remote | Show the host. |
      """

      blocks = Markdown.parse_blocks(String.trim_trailing(text, "\n"))

      assert [
               %{
                 kind: :table,
                 alignments: [:none, :none],
                 header: ["Situation", "What to show"],
                 rows: [
                   ["Local", "Show **bold** and `inline code`."],
                   ["Remote", "Show the host."]
                 ]
               }
             ] = blocks
    end

    test "parses column alignments and header-only tables" do
      text = """
      | A | B | C | D |
      | --- | :--- | :---: | ---: |
      """

      assert [
               %{
                 kind: :table,
                 alignments: [:none, :left, :center, :right],
                 header: ["A", "B", "C", "D"],
                 rows: []
               }
             ] = Markdown.parse_blocks(String.trim_trailing(text, "\n"))
    end

    test "unescapes escaped pipes while preserving escaped backslashes" do
      text = ~S"""
      | Expr | Result |
      | --- | --- |
      | `a \| b` | ok |
      | path\\ | done |
      | `x \\\| y` | `\|` |
      """

      assert [
               %{
                 kind: :table,
                 header: ["Expr", "Result"],
                 rows: [
                   ["`a | b`", "ok"],
                   ["path\\\\", "done"],
                   ["`x \\\\| y`", "`|`"]
                 ]
               }
             ] = Markdown.parse_blocks(String.trim_trailing(text, "\n"))
    end

    test "normalizes ragged body rows, pipe-less rows, and tables without outer pipes" do
      text = """
      Col1 | Col2 | Col3
      :--- | :---: | ---:
      Waiting
      | a |
      b | c | d | extra
      """

      assert [
               %{
                 kind: :table,
                 alignments: [:left, :center, :right],
                 header: ["Col1", "Col2", "Col3"],
                 rows: [
                   ["Waiting", "", ""],
                   ["a", "", ""],
                   ["b", "c", "d"]
                 ]
               }
             ] = Markdown.parse_blocks(String.trim_trailing(text, "\n"))
    end

    test "interrupts a preceding paragraph and stops before blank lines or other blocks" do
      text = """
      Intro line
      | A | B |
      | --- | --- |
      | 1 | 2 |

      Trailing note
      """

      blocks = Markdown.parse_blocks(String.trim_trailing(text, "\n"))

      assert [
               %{kind: :paragraph, lines: ["Intro line"]},
               %{kind: :table, header: ["A", "B"], rows: [["1", "2"]]},
               %{kind: :spacer, height: 1},
               %{kind: :paragraph, lines: ["Trailing note"]}
             ] = blocks

      assert [
               %{kind: :table, header: ["A", "B"], rows: [["1", "2"]]},
               %{kind: :heading, level: 2, text: "Next"}
             ] = Markdown.parse_blocks("| A | B |\n| --- | --- |\n| 1 | 2 |\n## Next")
    end

    test "keeps issue-number rows and headers starting with # as tables while preserving real headings" do
      text = """
      | Issue | Status |
      | --- | --- |
      | #123 | **ready** |
      #123 | **ready**
      # Heading ends table
      """

      assert [
               %{
                 kind: :table,
                 header: ["Issue", "Status"],
                 rows: [
                   ["#123", "**ready**"],
                   ["#123", "**ready**"]
                 ]
               },
               %{kind: :heading, level: 1, text: "Heading ends table"}
             ] = Markdown.parse_blocks(String.trim_trailing(text, "\n"))

      header_text = """
      #123 | #456
      --- | ---
      **Ready** | Queued
      """

      assert [
               %{
                 kind: :table,
                 alignments: [:none, :none],
                 header: ["#123", "#456"],
                 rows: [["**Ready**", "Queued"]]
               }
             ] = Markdown.parse_blocks(String.trim_trailing(header_text, "\n"))

      real_heading = """
      # | Status
      --- | ---
      1 | ok
      """

      assert [
               %{kind: :heading, level: 1, text: "| Status"},
               %{kind: :paragraph, lines: ["--- | ---", "1 | ok"]}
             ] = Markdown.parse_blocks(String.trim_trailing(real_heading, "\n"))
    end

    test "parses a one-column table whose header has no pipe when delimiter has one" do
      text = """
      Header
      | --- |
      | value |
      """

      assert [
               %{
                 kind: :table,
                 alignments: [:none],
                 header: ["Header"],
                 rows: [["value"]]
               }
             ] = Markdown.parse_blocks(String.trim_trailing(text, "\n"))
    end

    test "stops tables before paren-numbered lists, plus bullets, and tilde fences without dropping piped commands" do
      paren_list = """
      | Status |
      | --- |
      | Ready |
      1) Run `cat report | sort | uniq`
      """

      assert [
               %{kind: :table, header: ["Status"], rows: [["Ready"]]},
               %{kind: :paragraph, lines: ["1) Run `cat report | sort | uniq`"]}
             ] = Markdown.parse_blocks(String.trim_trailing(paren_list, "\n"))

      plus_bullet = """
      | Status |
      | --- |
      | Ready |
      + Run `cat report | sort | uniq`
      """

      assert [
               %{kind: :table, header: ["Status"], rows: [["Ready"]]},
               %{kind: :paragraph, lines: ["+ Run `cat report | sort | uniq`"]}
             ] = Markdown.parse_blocks(String.trim_trailing(plus_bullet, "\n"))

      tilde_fence = """
      | Status |
      | --- |
      | Ready |
      ~~~sh
      cat report | sort | uniq
      ~~~
      """

      assert [
               %{kind: :table, header: ["Status"], rows: [["Ready"]]},
               %{kind: :paragraph, lines: ["~~~sh", "cat report | sort | uniq", "~~~"]}
             ] = Markdown.parse_blocks(String.trim_trailing(tilde_fence, "\n"))
    end

    test "caps total table cells at 1024 and preserves readable text when exceeded" do
      header = "| C1 | C2 | C3 | C4 |"
      delim = "| --- | --- | --- | --- |"
      # 4 * (1 + 255) == 1024 (fits cap)
      rows_ok = List.duplicate("| 1 | 2 | 3 | 4 |", 255)

      assert [%{kind: :table, rows: parsed_rows}] =
               Markdown.parse_blocks(Enum.join([header, delim | rows_ok], "\n"))

      assert length(parsed_rows) == 255

      # 4 * (1 + 256) == 1028 (exceeds cap -> stays readable paragraph lines without padding)
      rows_over = List.duplicate("only-first-cell", 256)

      assert [%{kind: :paragraph, lines: lines}] =
               Markdown.parse_blocks(Enum.join([header, delim | rows_over], "\n"))

      assert length(lines) == 258
      assert hd(lines) == header
      assert List.last(lines) == "only-first-cell"
    end

    test "keeps invalid pipe lines, mismatched counts, rules, and >64 columns as paragraphs" do
      assert [%{kind: :paragraph, lines: ["| a | b |", "| c | d |"]}] =
               Markdown.parse_blocks("| a | b |\n| c | d |")

      assert [%{kind: :paragraph, lines: ["| a | b |", "| --- |"]}] =
               Markdown.parse_blocks("| a | b |\n| --- |")

      assert [%{kind: :paragraph, lines: ["Title"]}, %{kind: :rule}] =
               Markdown.parse_blocks("Title\n---")

      assert [%{kind: :paragraph, lines: ["| A |"]}, %{kind: :rule}] =
               Markdown.parse_blocks("| A |\n---")

      header_65 = "| " <> Enum.map_join(1..65, " | ", &"C#{&1}") <> " |"
      delim_65 = "| " <> Enum.map_join(1..65, " | ", fn _ -> "---" end) <> " |"

      assert [%{kind: :paragraph, lines: [^header_65, ^delim_65]}] =
               Markdown.parse_blocks(header_65 <> "\n" <> delim_65)
    end
  end
end
