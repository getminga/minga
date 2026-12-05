defmodule MingaEditor.Commands.JumpListKeysTest do
  @moduledoc """
  Wiring for the keys docs/design/keys.md moved: ⌃O / ⌃I (and Tab) walk the jump list across buffers, and `SPC ;` opens eval.

  The list's rules are covered by `MingaEditor.JumpListTest`; these tests prove the keys reach it through the real input path.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer.Process, as: BufferProcess

  @moduletag :tmp_dir

  @content Enum.map_join(0..29, "\n", &"line #{&1}")

  test "⌃O returns to where G started and ⌃I goes forward again" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5j")
    assert buffer_cursor(ctx) == {5, 0}

    send_keys_sync(ctx, "G")
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<C-o>")
    assert buffer_cursor(ctx) == {5, 0}

    send_keys_sync(ctx, "<C-i>")
    assert {29, _} = buffer_cursor(ctx)
  end

  test "jumping in one pane does not redirect the other pane's next edit" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5jG:vsplit<CR>kgg<Space>wl<C-o>dd")

    assert buffer_content(ctx) == String.replace(@content, "line 5\n", "")
  end

  test "a split inherits the walk position and closing it leaves the original walk intact" do
    ctx = start_editor(@content)
    original = active_window_id(ctx)
    send_keys_sync(ctx, "5jG<C-o>:vsplit<CR><Space>wl<C-i>")
    refute active_window_id(ctx) == original
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<Space>wh")
    assert active_window_id(ctx) == original
    assert buffer_cursor(ctx) == {5, 0}
    send_keys_sync(ctx, "<C-i>")
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<Space>wl<C-o>:close<CR>")
    assert active_window_id(ctx) == original
    send_keys_sync(ctx, "<C-o>")
    assert buffer_cursor(ctx) == {5, 0}
  end

  test "the previous-context mark is independent between splits" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5jG:vsplit<CR><Space>wlkgg<Space>wh''")
    assert buffer_cursor(ctx) == {5, 0}
    send_keys_sync(ctx, "<Space>wl''")
    assert buffer_cursor(ctx) == {28, 0}
  end

  test "the jump picker lists and walks the focused pane's own entries" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5jG<C-o>:vsplit<CR><Space>wl<C-i>kgg<Space>wh<Space>sj")
    await_picker_fetch(ctx)

    assert Enum.map(picker_state(ctx).items, &{&1.description, &1.active}) ==
             [{"line 29", false}, {"line 5", true}]

    send_keys_sync(ctx, "<CR>")
    assert {29, _} = buffer_cursor(ctx)
    send_keys_sync(ctx, "<C-o>")
    assert buffer_cursor(ctx) == {5, 0}

    send_keys_sync(ctx, "<Space>wl<Space>sj")
    await_picker_fetch(ctx)
    assert Enum.map(picker_state(ctx).items, & &1.description) == ["line 28", "line 29", "line 5"]
    send_keys_sync(ctx, "<CR>")
    assert {28, _} = buffer_cursor(ctx)
  end

  test "the jump picker does not offer a split-opening key" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5jG<Space>sj<C-v>")
    assert window_count(ctx) == 1
    assert picker_open?(ctx)
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<CR>")
    assert buffer_cursor(ctx) == {5, 0}
  end

  test "a jump picker whose opening pane closed cannot walk the surviving pane's history" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, ":vsplit<CR>5jG<Space>wl8jG<Space>sj")
    await_picker_fetch(ctx)
    assert Enum.map(picker_state(ctx).items, & &1.description) == ["line 8"]

    assert :ok = Minga.API.execute(:window_close, ctx.editor)
    assert window_count(ctx) == 1
    assert {29, _} = buffer_cursor(ctx)
    assert picker_open?(ctx)
    send_keys_sync(ctx, "<CR>")

    assert {29, _} = buffer_cursor(ctx)
  end

  test "a jump picker row for a retired buffer leaves the current cursor alone", %{tmp_dir: dir} do
    original = Path.join(dir, "original.txt")
    other = Path.join(dir, "other.txt")
    File.write!(original, @content)
    File.write!(other, "other 0\nother 1\nother 2")
    ctx = start_editor(@content, file_path: original)
    send_keys_sync(ctx, "5jG")
    open_file(ctx, other)
    other_buffer = active_buffer(ctx)
    send_keys_sync(ctx, "2j")
    open_file(ctx, original)
    send_keys_sync(ctx, "<Space>sj")
    await_picker_fetch(ctx)
    assert hd(picker_state(ctx).items).description == "other 2"

    assert {:ok, ^other} = BufferProcess.close_if_clean(other_buffer)
    wait_until(ctx, &(other_buffer not in &1.workspace.buffers.list))
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert {29, _} = buffer_cursor(ctx)
  end

  test "a closed buffer is skipped only in the panes whose history visited it", %{tmp_dir: dir} do
    other = Path.join(dir, "other.txt")
    File.write!(other, "other 0\nother 1\nother 2\n")
    ctx = start_editor(@content)
    send_keys_sync(ctx, "5jG:vsplit<CR><Space>wl")
    child = active_window_id(ctx)
    open_file(ctx, other)
    other_buffer = active_buffer(ctx)
    send_keys_sync(ctx, "2j<C-o>")
    assert active_window_id(ctx) == child
    assert active_window_buffer(ctx) == ctx.buffer
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<C-i>")
    assert active_window_id(ctx) == child
    assert active_window_buffer(ctx) == other_buffer
    assert BufferProcess.cursor(other_buffer) == {2, 0}

    send_keys_sync(ctx, "<Space>wh<C-o>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {5, 0}

    send_keys_sync(ctx, "<Space>wl<Space>bd<C-o><C-i>")
    assert active_window_id(ctx) == child
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_buffer(ctx) == ctx.buffer
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, ":close<CR><C-i>")
    assert window_count(ctx) == 1
    assert active_window_buffer(ctx) == ctx.buffer
    assert {29, _} = buffer_cursor(ctx)
  end

  test "Tab is ⌃I in Normal mode, as terminals send it" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "gg")
    send_keys_sync(ctx, "G")
    send_keys_sync(ctx, "<C-o>")
    assert {0, _} = buffer_cursor(ctx)

    send_key_sync(ctx, 9)
    assert {29, _} = buffer_cursor(ctx)
  end

  test "a confirmed search records where the search began" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "3j")
    send_keys_sync(ctx, "/line 20<CR>")
    assert {20, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<C-o>")
    assert buffer_cursor(ctx) == {3, 0}
  end

  test "moving within a line is not a jump" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "<C-o>")
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "⌃O and ⌃I cross buffers", %{tmp_dir: dir} do
    other = Path.join(dir, "other.txt")
    File.write!(other, "other 0\nother 1\nother 2\n")

    ctx = start_editor(@content)
    send_keys_sync(ctx, "G")
    open_file(ctx, other)
    other_buffer = editor_state(ctx).workspace.buffers.active
    refute other_buffer == ctx.buffer

    send_keys_sync(ctx, "<C-o>")
    assert editor_state(ctx).workspace.buffers.active == ctx.buffer
    assert {29, _} = buffer_cursor(ctx)

    send_keys_sync(ctx, "<C-o>")
    assert editor_state(ctx).workspace.buffers.active == ctx.buffer
    assert buffer_cursor(ctx) == {0, 0}

    send_keys_sync(ctx, "<C-i>")
    send_keys_sync(ctx, "<C-i>")
    assert editor_state(ctx).workspace.buffers.active == other_buffer
  end

  test "previewing buffers in a picker adds no jumps; the confirmed pick is one jump", %{
    tmp_dir: dir
  } do
    paths =
      for name <- ~w(b c d) do
        path = Path.join(dir, "#{name}.txt")
        File.write!(path, "#{name} 0\n#{name} 1\n#{name} 2\n")
        path
      end

    ctx = start_editor(@content)
    Enum.each(paths, &open_file(ctx, &1))
    origin = editor_state(ctx).workspace.buffers.active
    send_keys_sync(ctx, "2j")

    send_keys_sync(ctx, "<Space>bb")
    await_picker_fetch(ctx)
    send_keys_sync(ctx, "<C-j><C-j>")
    send_keys_sync(ctx, "<CR>")
    picked = editor_state(ctx).workspace.buffers.active
    refute picked == origin

    # The list holds the three :e jumps and the pick, in order; the previewed buffers added nothing.
    {entries, _index} =
      MingaEditor.JumpList.entries(MingaEditor.Editing.jump_list(editor_state(ctx)))

    [b, c, d] = paths

    assert Enum.map(entries, fn {buffer, {line, _col}} ->
             {BufferProcess.file_path(buffer), line}
           end) ==
             [{nil, 0}, {b, 0}, {c, 0}, {d, 2}]

    send_keys_sync(ctx, "<C-o>")
    assert editor_state(ctx).workspace.buffers.active == origin
    assert {2, 0} = BufferProcess.cursor(origin)
  end

  test "SPC ; opens the eval prompt" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<Space>;")
    assert editor_mode(ctx) == :eval
  end

  defp open_file(ctx, path) do
    :ok = Minga.API.execute({:execute_ex_command, {:edit, path}}, ctx.editor)
  end
end
