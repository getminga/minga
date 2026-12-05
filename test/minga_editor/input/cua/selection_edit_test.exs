defmodule MingaEditor.Input.CUA.SelectionEditTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  for {label, key, replacement} <- [
        {"typing", ?猫, "猫"},
        {"Return", 13, "\r\n"},
        {"Backspace", 127, ""},
        {"Delete", 0xF728, ""}
      ] do
    test "CUA #{label} replaces Select All as one undoable change" do
      original = "first\r\nβeta"
      ctx = start_editor(original, editing_model: :cua)
      send_key_sync(ctx, ?a, 2)
      assert editor_mode(ctx) == :visual
      send_key_sync(ctx, unquote(key))
      assert buffer_content(ctx) == unquote(replacement)
      refute editor_mode(ctx) == :visual
      send_key_sync(ctx, ?z, 2)
      assert buffer_content(ctx) == original
    end
  end

  for {label, key} <- [{"Escape", 27}, {"Left", 57_350}] do
    test "typing after #{label} does not replace the dismissed selection" do
      ctx = start_editor("abcd", editing_model: :cua)
      send_key_sync(ctx, ?a, 2)
      send_key_sync(ctx, unquote(key))
      refute editor_mode(ctx) == :visual
      send_key_sync(ctx, ?X)
      assert String.replace(buffer_content(ctx), "X", "") == "abcd"
      assert buffer_content(ctx) =~ "X"
    end
  end

  test "refusing to replace a read-only selection leaves it available for retry" do
    ctx = start_editor("αβ", editing_model: :cua)
    send_key_sync(ctx, ?a, 2)
    :ok = Buffer.set_read_only(ctx.buffer, true)
    send_key_sync(ctx, ?x)
    assert buffer_content(ctx) == "αβ"
    assert editor_mode(ctx) == :visual
    :ok = Buffer.set_read_only(ctx.buffer, false)
    send_key_sync(ctx, ?y)
    assert buffer_content(ctx) == "y"
  end
end
