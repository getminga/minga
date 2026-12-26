defmodule MingaEditor.IndentTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Test.ParserQueryFixture
  alias MingaEditor.Input.Ordered

  test "newline indentation converts parser levels before subsequent insert keys" do
    for {style, indent} <- [spaces: "    ", tabs: "\t\t"] do
      ctx = with_parser("prefix")
      buffer = ctx.buffer
      assert {:ok, ^style} = Buffer.set_option(buffer, :indent_with, style)
      assert {:ok, 2} = Buffer.set_option(buffer, :tab_width, 2)

      send_keys_sync(ctx, "A<CR>suffix<Esc>")
      assert_receive {:parser_query, reply, ^buffer, _, {:indent, 1}, _}
      assert buffer_content(ctx) == "prefix\n"
      GenServer.reply(reply, {:ok, 2})
      await_input(ctx)
      assert buffer_content(ctx) == "prefix\n" <> indent <> "suffix"
    end
  end

  test "an unanswered indent copies only the current original line's indentation" do
    ctx = with_parser("  parent")
    buffer = ctx.buffer
    send_keys_sync(ctx, "ochild<Esc>")
    assert_receive {:parser_query, dropped, ^buffer, _, {:indent, 1}, _}
    expire_indent(ctx)
    await_input(ctx)
    assert buffer_content(ctx) == "  parent\n  child"

    GenServer.reply(dropped, {:ok, 20})
    await_input(ctx)
    assert buffer_content(ctx) == "  parent\n  child"
  end

  test "a stale indent timeout cannot insert whitespace after an external replacement" do
    ctx = with_parser("  parent")
    buffer = ctx.buffer
    send_keys_sync(ctx, "ochild<Esc>")
    assert_receive {:parser_query, _dropped, ^buffer, _, {:indent, 1}, _}

    :ok = Buffer.replace_content(buffer, "unrelated\n")
    Buffer.move_to(buffer, {1, 0})
    expire_indent(ctx)
    await_input(ctx)
    assert buffer_content(ctx) == "unrelated\nchild"
  end

  test "open above the first line retains its explicit fallback and CRLF" do
    ctx = with_parser("  parent\r\nother")
    buffer = ctx.buffer
    send_keys_sync(ctx, "Ochild<Esc>")
    assert_receive {:parser_query, reply, ^buffer, _, {:indent, 0}, _}
    GenServer.reply(reply, {:ok, nil})
    await_input(ctx)
    assert buffer_content(ctx) == "  child\r\n  parent\r\nother"
  end

  test "reindent applies a whole range from one revision and one undo reverses it" do
    original = "  parent\nchild\nleaf"
    ctx = with_parser(original)
    buffer = ctx.buffer
    send_keys_sync(ctx, "=G")
    assert_receive {:parser_query, parent, ^buffer, sequence, {:indent, 0}, _}
    GenServer.reply(parent, {:ok, 0})
    assert_receive {:parser_query, child, ^buffer, ^sequence, {:indent, 1}, _}
    GenServer.reply(child, {:ok, 1})
    assert_receive {:parser_query, leaf, ^buffer, ^sequence, {:indent, 2}, _}
    assert buffer_content(ctx) == original
    GenServer.reply(leaf, {:ok, nil})
    await_input(ctx)
    assert buffer_content(ctx) == "parent\n  child\n  leaf"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == original
  end

  test "character reindent refuses a different document installed during the indent request" do
    ctx = with_parser("a,b\nother")
    buffer = ctx.buffer
    send_keys_sync(ctx, "=f,")
    assert_receive {:parser_query, reply, ^buffer, _, {:indent, 0}, _}
    :ok = Buffer.replace_content(buffer, "unrelated\nother")
    GenServer.reply(reply, {:ok, 3})
    await_input(ctx)
    assert buffer_content(ctx) == "unrelated\nother"
  end

  defp expire_indent(ctx) do
    key = Ordered.waiting_for(editor_state(ctx))
    send(ctx.editor, {:ordered_input_timeout, key})
  end

  defp with_parser(text) do
    parser =
      start_supervised!(Supervisor.child_spec({ParserQueryFixture, self()}, id: make_ref()))

    options = start_supervised!({Minga.Config.Options, name: nil}, id: make_ref())

    start_editor(text,
      options_server: options,
      parser_manager: parser,
      parser_query_timeout: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
    )
  end
end
