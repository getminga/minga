defmodule MingaEditor.Input.KeyboardOwnerTraceTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.WindowTree

  test "an untagged key follows live pane focus even when its previous owner showed the same buffer" do
    ctx = start_editor("abcdef\nsecond line")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    [left, right] = WindowTree.leaves(split.workspace.windows.tree)
    assert split.workspace.windows.map[left].content == split.workspace.windows.map[right].content

    focus(ctx, right)
    send_keys_sync(ctx, "3l")
    focus(ctx, left)
    send_keys_sync(ctx, "0")
    initial = editor_state(ctx)
    assert %{surface: :editor, window_id: ^left} = FocusOwner.derive(initial)
    assert buffer_cursor(ctx) == {0, 0}
    assert initial.workspace.windows.map[right].cursor == {0, 3}

    # A raw key contains no pane witness. The very same packet can belong to a
    # click-then-type sequence (the click's focus request precedes the key), or
    # to a key captured on the old frame while an independent focus change is
    # already queued at the editor. BEAM sees only the ordered messages.
    assert {:ok, key} = Protocol.decode_event(<<0x01, ?l::32, 0::8, 42::32>>)
    assert key == {:key_press, ?l, 0, 42}
    generation = initial.workspace.windows.map[right].accessibility_generation
    send(ctx.editor, {:minga_input, {:gui_action, {:focus_window, right, generation}}})
    send(ctx.editor, {:minga_input, key})

    final = editor_state(ctx)
    assert %{surface: :editor, window_id: ^right} = FocusOwner.derive(final)
    assert buffer_cursor(ctx) == {0, 4}
    assert final.workspace.windows.map[left].cursor == {0, 0}
    assert buffer_content(ctx) == "abcdef\nsecond line"
  end

  @tag :tmp_dir
  test "focusing another writable pane ends Visual before the next operator", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, "0vl")
    assert editor_mode(ctx) == :visual
    focus(ctx, destination)
    send_keys_sync(ctx, "d")

    assert Buffer.content(target) == "beta\ntwo"
    assert buffer_content(ctx) == "alpha\none"
    assert editor_mode(ctx) == :operator_pending
    send_keys_sync(ctx, "d")
    assert Buffer.content(target) == "two"
    assert buffer_content(ctx) == "alpha\none"
  end

  test "linewise Visual ends on focus handoff between panes sharing a writable buffer" do
    ctx = start_editor("alpha\nbeta\ngamma")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    [source, destination] = WindowTree.leaves(split.workspace.windows.tree)
    assert split.workspace.windows.map[source].content == {:buffer, ctx.buffer}
    assert split.workspace.windows.map[destination].content == {:buffer, ctx.buffer}

    focus(ctx, destination)
    send_keys_sync(ctx, "G0")
    focus(ctx, source)
    send_keys_sync(ctx, "ggVj")
    assert editor_mode(ctx) == :visual
    focus(ctx, destination)
    assert editor_mode(ctx) == :normal
    assert buffer_cursor(ctx) == {2, 0}
    send_keys_sync(ctx, "d")

    assert buffer_content(ctx) == "alpha\nbeta\ngamma"
    assert editor_mode(ctx) == :operator_pending
  end

  test "stale, missing and already-focused pane requests preserve a live selection" do
    ctx = start_editor("alpha\nbeta")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    %{active: source, map: panes} = split.workspace.windows
    [destination] = Map.keys(panes) -- [source]
    send_keys_sync(ctx, "0vl")

    for action <- [
          {:focus_window, destination, panes[destination].accessibility_generation + 1},
          {:focus_window, 65_533, panes[destination].accessibility_generation},
          {:focus_window, source, panes[source].accessibility_generation}
        ] do
      send_gui_action(ctx, action)
      assert editor_mode(ctx) == :visual
      assert %{surface: :editor, window_id: ^source} = FocusOwner.derive(editor_state(ctx))
    end

    send_keys_sync(ctx, "d")
    assert buffer_content(ctx) == "pha\nbeta"
  end

  @tag :tmp_dir
  test "an operator started in one file cannot delete text in the next pane", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, "d")
    assert editor_mode(ctx) == :operator_pending
    focus(ctx, destination)
    send_keys_sync(ctx, "w")
    assert Buffer.content(target) == "beta\ntwo"
    assert buffer_content(ctx) == "alpha\none"
    assert Buffer.cursor(target) == {1, 0}
  end

  @tag :tmp_dir
  test "a captured replacement does not reinterpret the next pane's delete key", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, "r")
    focus(ctx, destination)
    send_keys_sync(ctx, "x")
    assert Buffer.content(target) == "eta\ntwo"
    assert buffer_content(ctx) == "alpha\none"
  end

  @tag :tmp_dir
  test "a handoff abandons a count and selected register without losing its contents", %{
    tmp_dir: dir
  } do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, "\"ayy\"a3")
    focus(ctx, destination)
    send_keys_sync(ctx, "x")
    assert Buffer.content(target) == "eta\ntwo"

    assert MingaEditor.State.Registers.get(editor_state(ctx).workspace.editing.reg, "a") ==
             {"alpha\n", :linewise}
  end

  test "a shared-buffer handoff preserves the last completed edit, not the abandoned operator" do
    ctx = start_editor("alpha\nbeta")
    split = send_keys_sync(ctx, ":vsplit<CR>")
    [left, right] = WindowTree.leaves(split.workspace.windows.tree)
    focus(ctx, right)
    send_keys_sync(ctx, "j0")
    focus(ctx, left)
    send_keys_sync(ctx, "0xd")
    focus(ctx, right)
    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "lpha\neta"
  end

  @tag :tmp_dir
  test "a recorded pane handoff cannot turn later movement into a macro delete", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, "qad")
    focus(ctx, destination)
    send_keys_sync(ctx, "wqgg@a")
    assert Buffer.content(target) == "beta\ntwo"
    assert Buffer.cursor(target) == {1, 0}
  end

  @tag :tmp_dir
  test "an open leader prefix cannot consume the new pane's first key", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    send_keys_sync(ctx, " ")
    refute is_nil(editor_state(ctx).shell_runtime.state.whichkey.node)
    focus(ctx, destination)
    send_keys_sync(ctx, "x")
    assert Buffer.content(target) == "eta\ntwo"
    assert is_nil(editor_state(ctx).shell_runtime.state.whichkey.node)
  end

  @tag :tmp_dir
  test "stale, missing and same-pane focus leave a pending operator usable", %{tmp_dir: dir} do
    {ctx, destination, target} = writable_panes(dir)
    %{active: source, map: panes} = editor_state(ctx).workspace.windows
    send_keys_sync(ctx, "d")

    send_gui_action(
      ctx,
      {:focus_window, destination, panes[destination].accessibility_generation + 1}
    )

    send_gui_action(ctx, {:focus_window, 65_533, panes[destination].accessibility_generation})
    focus(ctx, source)
    send_keys_sync(ctx, "d")
    assert buffer_content(ctx) == "one"
    assert Buffer.content(target) == "beta\ntwo"
  end

  defp writable_panes(dir) do
    first = Path.join(dir, "first.txt")
    second = Path.join(dir, "second.txt")
    File.write!(first, "alpha\none")
    File.write!(second, "beta\ntwo")
    ctx = start_editor("alpha\none", file_path: first, project_root: dir)
    split = send_keys_sync(ctx, ":vsplit<CR>")
    %{active: destination, map: panes} = split.workspace.windows
    [source] = Map.keys(panes) -- [destination]
    assert :ok = MingaEditor.open_file(ctx.editor, second)
    {:buffer, target} = editor_state(ctx).workspace.windows.map[destination].content
    refute target == ctx.buffer
    focus(ctx, source)
    {ctx, destination, target}
  end

  defp focus(ctx, id) do
    generation = editor_state(ctx).workspace.windows.map[id].accessibility_generation
    send_gui_action(ctx, {:focus_window, id, generation})
  end
end
