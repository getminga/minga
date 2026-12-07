defmodule Minga.Storyboard.VisualRangeTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Test.EditorCase
  alias Minga.Test.HeadlessPort
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Editing

  @moduletag :storyboard

  for {id, kind, anchor, caret, bytes} <- [
        {"edit.visual.single", :char, {293, 21}, {293, 21}, "n"},
        {"edit.visual", :char, {293, 21}, {293, 25}, "norma"},
        {"edit.visual.line", :line, {293, 0}, {295, 21},
         "               file: normalize_path(file),\n               line: line_num,\n               col: 0,\n"}
      ] do
    @tag scenario: id
    test "#{id} selects exact source bytes without editing the file" do
      session = Registry.drive(unquote(id), rendering: :enabled)
      buffer = EditorCase.active_window_buffer(session.ctx)
      before = Buffer.content(buffer)

      assert_selection(
        session,
        buffer,
        unquote(kind),
        unquote(anchor),
        unquote(caret),
        unquote(bytes)
      )

      Session.press(session, "esc") |> Session.await_frame()
      assert Session.model(session).mode == :normal
      assert Buffer.cursor(buffer) == unquote(caret)
      assert Buffer.content(buffer) == before
      assert window(session).resident_semantics.selection == nil
    end
  end

  @tag scenario: "minga.act_menu.selection"
  test "Act leaves the entire three-line mixed selection intact, including the human edit" do
    session = Registry.drive("minga.act_menu.selection", rendering: :enabled)
    buffer = EditorCase.active_window_buffer(session.ctx)
    before = Buffer.content(buffer)

    expected =
      "           line: 1,\n" <>
        "           col: min(col, byte_size(text)),\n" <>
        ~S'           text: String.trim_trailing(text, "\n") |> String.trim_trailing("\r")' <>
        "\n"

    assert %{visual_type: :line, visual_anchor: {259, _} = anchor} =
             Editing.mode_state(EditorCase.editor_state(session.ctx))

    assert {261, _} = caret = Buffer.cursor(buffer)
    assert_selection(session, buffer, :line, anchor, caret, expected)
    assert Session.model(session).focus.surface == :act_menu

    Session.press(session, "esc") |> Session.await_frame()
    assert Session.model(session).focus.surface == :editor
    assert_selection(session, buffer, :line, anchor, caret, expected)

    Session.press(session, "esc") |> Session.await_frame()
    assert Session.model(session).mode == :normal
    assert Buffer.content(buffer) == before
    assert Buffer.cursor(buffer) == caret
    assert window(session).resident_semantics.selection == nil
  end

  defp assert_selection(
         session,
         buffer,
         kind,
         {first, first_col} = anchor,
         {last, last_col} = caret,
         bytes
       ) do
    assert %{visual_type: ^kind, visual_anchor: ^anchor} =
             Editing.mode_state(EditorCase.editor_state(session.ctx))

    assert Buffer.cursor(buffer) == caret

    selected =
      case kind do
        :char -> Buffer.text_between_inclusive(buffer, anchor, caret)
        :line -> Buffer.linewise_register_text(buffer, first, last)
      end

    assert selected == bytes

    %{rows: rows, resident_semantics: %{selection: selection}} = window(session)
    assert selection.type == kind
    assert Enum.at(rows, selection.start_row).buf_line == first
    assert Enum.at(rows, selection.end_row).buf_line == last

    if kind == :char do
      assert selection.start_col == first_col
      assert selection.end_col == last_col + 1
    end
  end

  defp window(session) do
    Session.await_frame(session)
    HeadlessPort.window(session.ctx.port, Session.window_id(session))
  end
end
