defmodule MingaEditor.Input.CUA.SelectionEditTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  for {label, key, replacement} <- [
        {"typing", ?猫, "猫"},
        {"Return", 13, "\r\n"},
        {"Backspace", 127, ""},
        {"Delete", 0xF728, ""},
        {"Forward Delete (57376)", 57_376, ""}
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

  test "typing after a backward mouse drag replaces only the highlighted word" do
    ctx = start_editor("one two three", editing_model: :cua)
    state = editor_state(ctx)
    window = state.workspace.windows.active
    %{content: {row, col, _, _}} = MingaEditor.Layout.get(state).window_layouts[window]
    text_col = col + MingaEditor.Mouse.HitTest.buffer_gutter_width(ctx.buffer, 1)

    for {event, at} <- [press: 6, drag: 4, release: 4] do
      send(ctx.editor, {:minga_input, {:mouse_event, row, text_col + at, :left, 0, event, 1}})
    end

    assert editor_mode(ctx) == :visual
    send_key_sync(ctx, ?猫)
    assert buffer_content(ctx) == "one 猫 three"
    send_key_sync(ctx, ?!)
    assert buffer_content(ctx) == "one 猫! three"
  end

  for {label, key} <- [{"Backspace", 127}, {"Delete", 0xF728}] do
    test "#{label} removes a triple-clicked line including its separator, without cutting it" do
      source = "first\r\nselected\r\nlast"
      ctx = start_editor(source, editing_model: :cua)
      state = editor_state(ctx)
      window = state.workspace.windows.active
      %{content: {row, col, _, _}} = MingaEditor.Layout.get(state).window_layouts[window]
      text_col = col + MingaEditor.Mouse.HitTest.buffer_gutter_width(ctx.buffer, 3)

      for event <- [:press, :release] do
        send(ctx.editor, {:minga_input, {:mouse_event, row + 1, text_col, :left, 0, event, 3}})
      end

      assert editor_state(ctx).workspace.editing.mode_state.visual_type == :line
      clipboard = state.interaction.clipboard_server
      before = Minga.Clipboard.read(clipboard)
      send_key_sync(ctx, unquote(key))
      assert buffer_content(ctx) == "first\r\nlast"
      assert Minga.Clipboard.read(clipboard) == before
      send_key_sync(ctx, ?z, 2)
      assert buffer_content(ctx) == source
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
