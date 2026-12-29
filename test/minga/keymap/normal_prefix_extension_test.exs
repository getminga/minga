defmodule Minga.Keymap.NormalPrefixExtensionTest do
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Keymap.Active
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Shell.Runtime

  test "extension-provided normal prefix bindings dispatch through live normal mode" do
    keymap = start_supervised!({Active, name: nil})
    source = {:extension, :normal_prefix_probe}

    assert :ok =
             Active.bind(keymap, :normal, "] c", :move_to_document_end, "Next change",
               source: source
             )

    ctx = start_editor("one\ntwo\nthree", keymap_server: keymap)

    assert {:ok, bindings} = KeyDispatch.command_bindings(editor_state(ctx), :text)
    assert "] c" in bindings[:move_to_document_end]

    send_keys_sync(ctx, "]")

    whichkey = Runtime.state(editor_state(ctx).shell_runtime).whichkey
    assert %{description: "Next change"} = whichkey.node.children[{?c, 0}]

    send_keys_sync(ctx, "c")
    assert Buffer.cursor(ctx.buffer) == {2, 4}

    assert :ok = Active.unregister_source(keymap, source)
    :ok = Buffer.move_to(ctx.buffer, {0, 0})

    send_keys_sync(ctx, "]c")
    assert Buffer.cursor(ctx.buffer) == {0, 0}
  end

  test "unloading an extension clears a pending normal prefix" do
    keymap = start_supervised!({Active, name: nil})
    source = {:extension, :normal_prefix_unload}

    assert :ok =
             Active.bind(keymap, :normal, "] c", :move_to_document_end, "Next change",
               source: source
             )

    ctx = start_editor("one\ntwo\nthree", keymap_server: keymap)
    send_keys_sync(ctx, "]")

    whichkey = Runtime.state(editor_state(ctx).shell_runtime).whichkey
    assert %{description: "Next change"} = whichkey.node.children[{?c, 0}]

    assert :ok = Active.unregister_source(keymap, source)
    send_keys_sync(ctx, "c")

    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert Runtime.state(editor_state(ctx).shell_runtime).whichkey.node == nil
  end
end
