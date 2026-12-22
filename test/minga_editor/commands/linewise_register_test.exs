defmodule MingaEditor.Commands.LinewiseRegisterTest do
  @moduledoc """
  Regression coverage for linewise p/P preserving meaningful trailing empty rows.

  These tests drive the real yank and put key commands through a headless editor.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Test.Call
  alias MingaEditor.VimState

  test "yank, delete, and put preserve line separators across linewise and characterwise matrices" do
    ctx = start_editor("")

    for {keys, source, expected} <- [
          {"yyp", "alpha\r\nbeta\r\ngamma\r\n", "alpha\r\nalpha\r\nbeta\r\ngamma\r\n"},
          {"yyP", "alpha\r\nbeta\r\ngamma\r\n", "alpha\r\nalpha\r\nbeta\r\ngamma\r\n"},
          {"2yy2p", "a\r\nb\r\nc\r\n", "a\r\na\r\nb\r\na\r\nb\r\nb\r\nc\r\n"},
          {"2yy2P", "a\r\nb\r\nc\r\n", "a\r\nb\r\na\r\nb\r\na\r\nb\r\nc\r\n"},
          {~S["ayyj"Ayyj"a2p], "a\r\nb\r\nc\r\n", "a\r\nb\r\nc\r\na\r\nb\r\na\r\nb\r\n"},
          {
            ~S[2G0"ay2$gg"Ayy"ap],
            "alpha\r\nbeta\r\ngamma",
            "alpha\r\nbeta\r\ngamma\r\nalpha\r\nbeta\r\ngamma"
          },
          {
            ~S["ayy2G0"Ay2$gg"ap],
            "alpha\r\nbeta\r\ngamma",
            "alpha\r\nalpha\r\nbeta\r\ngamma\r\nbeta\r\ngamma"
          },
          {~S[G"ayygg"Ayy"ap], "a\r\nb\r", "a\r\nb\r\r\na\r\nb\r"},
          {"2yy2P", "界🙂\r\ncafé\r\n終\r\n", "界🙂\r\ncafé\r\n界🙂\r\ncafé\r\n界🙂\r\ncafé\r\n終\r\n"},
          {"2yyjp", "a\r\n\r\nc\r\n", "a\r\n\r\na\r\n\r\nc\r\n"},
          {"2yyjP", "a\r\n\r\nc\r\n", "a\r\na\r\n\r\n\r\nc\r\n"},
          {"Vjyp", "a\r\nb\r\nc\r\n", "a\r\nb\r\na\r\nb\r\nc\r\n"},
          {"ddP", "a\r\nb\r\nc\r\n", "a\r\nb\r\nc\r\n"},
          {"jyyP", "a\r\nb\r\n", "a\r\nb\r\nb\r\n"},
          {"jyyp", "a\r\nb\r\n", "a\r\nb\r\nb\r\n"},
          {"Gyyp", "a\r\nb", "a\r\nb\r\nb"},
          {"GyyP", "a\r\nb", "a\r\nb\r\nb"},
          {"yyp", "a\rb\r\nc\nlast\r\n", "a\rb\r\na\rb\r\nc\nlast\r\n"},
          {"2yyjp", "a\r\nb\nc\r\n", "a\r\nb\na\nb\nc\r\n"},
          {"Gyyp", "a\r\nb\r", "a\r\nb\r\r\nb\r"},
          {"vlyjp", "AB\r\nTARGET\r\n", "AB\r\nTAABRGET\r\n"}
        ] do
      reset_editor(ctx, source)
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == expected,
             "#{inspect(keys)} on #{inspect(source)} produced #{inspect(buffer_content(ctx))}, expected #{inspect(expected)}"
    end
  end

  @tag :tmp_dir
  test ":w writes exact LF and CRLF bytes after linewise yank and put", %{tmp_dir: root} do
    for {name, source, expected} <- [
          {"lf.txt", "alpha\nbeta\n", "alpha\nalpha\nbeta\n"},
          {"crlf.txt", "alpha\r\nbeta\r\n", "alpha\r\nalpha\r\nbeta\r\n"}
        ] do
      suffix = System.unique_integer([:positive])
      path = Path.join(root, "#{suffix}_#{name}")
      File.write!(path, source)
      ctx = start_editor(source, file_path: path, project_root: root)
      send_keys_sync(ctx, "yyp:w<CR>")
      assert File.read!(path) == expected
    end
  end

  test "counted dd and yy at EOF preserve only actual rows for LF and CRLF" do
    ctx = start_editor("")

    for separator <- ["\n", "\r\n"],
        {suffix, count} <- [{"", 2}, {"\n", 2}, {"\n", 99}, {"\n\n", 2}, {"\n\n", 99}] do
      source = String.replace("one\ntwo" <> suffix, "\n", separator)
      deleted = if suffix == "", do: "one", else: "one" <> separator
      # When deletion removes the only separator, a subsequent put defaults to LF.
      restored = if suffix == "", do: "one\ntwo", else: source
      register = if suffix == "\n\n", do: "two\n\n", else: "two\n"

      reset_editor(ctx, source)
      send_keys_sync(ctx, "j#{count}dd")
      assert buffer_content(ctx) == deleted
      assert buffer_cursor(ctx) == {0, 0}
      send_keys_sync(ctx, "p")
      assert buffer_content(ctx) == restored
      assert buffer_cursor(ctx) == {1, 0}

      reset_editor(ctx, source)
      send_keys_sync(ctx, "j#{count}yy")
      assert buffer_cursor(ctx) == {1, 0}
      send_keys_sync(ctx, "P")
      inserted = String.replace(register, "\n", separator)

      assert buffer_content(ctx) ==
               "one" <>
                 separator <>
                 inserted <>
                 "two" <> String.replace(suffix, "\n", separator)
    end
  end

  test "99dd, undo, and put preserve the empty destination row only" do
    ctx = start_editor("")

    for separator <- ["\n", "\r\n"],
        {put, expected, cursor} <- [
          {"p", "\none\ntwo", {1, 0}},
          {"P", "one\ntwo\n", {0, 0}}
        ] do
      source = Enum.join(["one", "two", ""], separator)
      reset_editor(ctx, source)

      send_keys_sync(ctx, "99dd")
      assert buffer_content(ctx) == ""
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == source

      # The empty destination has no terminator to inherit: both puts use LF.
      send_keys_sync(ctx, "gg99dd#{put}")
      assert buffer_content(ctx) == expected
      assert buffer_cursor(ctx) == cursor
    end
  end

  for {source_separator, destination_separator} <- [{"\r\n", "\n"}, {"\n", "\r\n"}] do
    @tag :tmp_dir
    test "linewise registers transfer from #{inspect(source_separator)} to #{inspect(destination_separator)}",
         %{tmp_dir: root} do
      source = Enum.join(["a", "", "b"], unquote(source_separator))
      destination = Enum.join(["target", "anchor", ""], unquote(destination_separator))
      suffix = System.unique_integer([:positive])
      source_path = Path.join(root, "source_#{suffix}.txt")
      destination_path = Path.join(root, "destination_#{suffix}.txt")
      File.write!(source_path, source)
      File.write!(destination_path, destination)
      ctx = start_editor(source, file_path: source_path, project_root: root)

      send_keys_sync(ctx, "2yy")
      :ok = MingaEditor.open_file(ctx.editor, destination_path)
      send_keys_sync(ctx, "p")

      active_buffer = active_window_buffer(ctx)

      assert Buffer.content(active_buffer) ==
               Enum.join(["target", "a", "", "anchor", ""], unquote(destination_separator))
    end
  end

  test "p and P preserve trailing empty, all-empty, nonblank, and characterwise yanks" do
    ctx = start_editor("")

    for {source, keys, expected} <- [
          {"FIRST\n\nTARGET\nANCHOR", "Vjyjp", "FIRST\n\nTARGET\nFIRST\n\nANCHOR"},
          {"FIRST\n\nTARGET\nANCHOR", "VjyjP", "FIRST\n\nFIRST\n\nTARGET\nANCHOR"},
          {"FIRST\n\nTARGET", "VjyjGp", "FIRST\n\nTARGET\nFIRST\n"},
          {"FIRST\n\nTARGET", "VjyjGP", "FIRST\n\nFIRST\n\nTARGET"},
          {"\nTARGET", "yyjGp", "\nTARGET\n"},
          {"\n\nTARGET", "Vjyjp", "\n\nTARGET\n\n"},
          {"FIRST\nSECOND\nTARGET", "Vjyjp", "FIRST\nSECOND\nTARGET\nFIRST\nSECOND"},
          {"AB\nTARGET", "vlyjp", "AB\nTAABRGET"}
        ] do
      reset_editor(ctx, source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == expected
    end
  end

  defp reset_editor(ctx, content) do
    :ok = Buffer.replace_content(ctx.buffer, content)
    :ok = Buffer.move_to(ctx.buffer, {0, 0})

    _ =
      Call.replace_state(ctx.editor, fn state ->
        put_in(state.workspace.editing, VimState.new())
      end)

    :ok
  end
end
