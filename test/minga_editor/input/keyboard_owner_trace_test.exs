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

  defp focus(ctx, id) do
    generation = editor_state(ctx).workspace.windows.map[id].accessibility_generation
    send_gui_action(ctx, {:focus_window, id, generation})
  end
end
