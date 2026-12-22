defmodule MingaEditor.Integration.MatchItemTest do
  # Uses the global ParserManager because commands request match items through the production parser.
  use Minga.Test.EditorCase, async: false

  alias Minga.Buffer
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  # Parser-backed structural navigation remains a focused integration contract.
  @moduletag :heavy

  setup do
    if Process.whereis(Minga.Parser.Manager) == nil do
      start_supervised!({Minga.Parser.Pool, []})
    end

    :ok
  end

  describe "% match item motion" do
    test "jumps from Elixir def to matching end" do
      content = "def foo do\n  :ok\nend\n"
      ctx = start_editor(content, file_path: tmp_file("match_item.ex", content))
      assert Minga.Buffer.Process.filetype(ctx.buffer) == :elixir
      wait_for_highlight(ctx)

      keys(ctx, "%")

      assert buffer_cursor(ctx) == {2, 0}
    end

    test "jumps between string delimiters" do
      content = "message = \"hello\"\n"
      ctx = start_editor(content, file_path: tmp_file("match_item.js", content))
      wait_for_highlight(ctx)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == content
      keys(ctx, "llllllllll")
      assert buffer_cursor(ctx) == {0, 10}

      keys(ctx, "%")

      assert buffer_cursor(ctx) == {0, 16}
    end

    test "delete operator with match item deletes through keyword" do
      content = "def foo do\n  :ok\nend\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_delete.ex", content))
      wait_for_highlight(ctx)

      keys(ctx, "d%")

      assert buffer_content(ctx) == "\n"
    end

    test "delete operator with reverse match item deletes the full keyword range" do
      content = "def foo do\n  :ok\nend\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_reverse_delete.ex", content))
      wait_for_highlight(ctx)

      keys(ctx, "3Gd%")

      assert buffer_content(ctx) == "\n"
    end

    test "a counted delete commits adjacent match pairs from one exact syntax tree" do
      content = "[1][2]\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_counted.js", content))
      wait_for_highlight(ctx)

      keys(ctx, "2d%")
      assert buffer_content(ctx) == "\n"
      keys(ctx, "u")
      assert buffer_content(ctx) == content
    end

    test "counted yank still copies the same pair without advancing the cursor" do
      content = "(a)(b)\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_yank.js", content))
      wait_for_highlight(ctx)

      keys(ctx, "2y%")
      assert {0, 0} == buffer_cursor(ctx)

      assert {"(a)", :charwise} ==
               ctx |> editor_state() |> Editing.registers() |> Registers.get("")

      assert buffer_content(ctx) == content
    end

    test "counted shift changes the matched lines by the full number of levels" do
      content = "(a)\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_shift.js", content))
      Buffer.set_option(ctx.buffer, :indent_with, :spaces)
      Buffer.set_option(ctx.buffer, :tab_width, 2)
      wait_for_highlight(ctx)

      keys(ctx, "2>%")
      assert buffer_content(ctx) == "    (a)\n"
      assert buffer_cursor(ctx) == {0, 4}

      keys(ctx, "2<%")
      assert buffer_content(ctx) == content
      assert buffer_cursor(ctx) == {0, 0}
    end

    test "delete operator with no match is a no-op" do
      content = "word\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_no_match.txt", content))

      keys(ctx, "d%")

      assert buffer_content(ctx) == content
      assert buffer_cursor(ctx) == {0, 0}
    end

    test "comment operator with match item comments the matched keyword range" do
      content = "def foo do\n  :ok\nend\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_comment.ex", content))
      wait_for_highlight(ctx)

      keys(ctx, "gc%")

      assert buffer_content(ctx) == "# def foo do\n#   :ok\n# end\n"
    end

    test "delete operator with tag match item deletes the full tag name token" do
      content = "<h1>x</h1>\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_tag_delete.html", content))
      wait_for_highlight(ctx)

      keys(ctx, "ld%")

      assert buffer_content(ctx) == "<>\n"
    end

    test "visual match item extends selection cursor to match" do
      content = "def foo do\n  :ok\nend\n"
      ctx = start_editor(content, file_path: tmp_file("match_item_visual.ex", content))
      wait_for_highlight(ctx)

      keys(ctx, "v%")

      assert editor_mode(ctx) == :visual
      assert buffer_cursor(ctx) == {2, 0}
    end

    test "plain text without a grammar is a no-op" do
      content = "(hello)\n"
      ctx = start_editor(content, file_path: tmp_file("match_item.txt", content))

      keys(ctx, "%")

      assert buffer_cursor(ctx) == {0, 0}
    end
  end

  defp keys(ctx, sequence) do
    send_keys_sync(ctx, sequence)
    await_input(ctx)
  end

  defp wait_for_highlight(ctx) do
    wait_until(
      ctx,
      fn state ->
        state
        |> MingaEditor.HighlightSync.get_active_highlight()
        |> MingaEditor.UI.Highlight.has_line_spans?()
      end
    )
  end

  defp tmp_file(name, content) do
    path = Path.join(Minga.Test.TempDir.create!(), name)
    File.write!(path, content)
    path
  end
end
