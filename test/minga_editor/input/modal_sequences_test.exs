defmodule MingaEditor.Input.ModalSequencesTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled
  use ExUnitProperties

  alias MingaEditor.FocusOwner
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State.WhichKey

  # The modal-fsm model uses a fixture trie. These traces use the installed
  # defaults and observe the actual buffer, which-key path and keyboard owner.
  @source "alpha word\nbravo word\ncharlie word\ndelta word"

  test "Normal moves, Insert types Vim keys and SPC, and Visual acts on the selection" do
    ctx = start_editor("abcdef")
    assert editor_mode(ctx) == :normal

    send_keys_sync(ctx, "2l")
    assert buffer_cursor(ctx) == {0, 2}
    assert buffer_content(ctx) == "abcdef"

    send_keys_sync(ctx, "0i")
    assert editor_mode(ctx) == :insert
    send_keys_sync(ctx, "v<SPC>x<Esc>")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "v xabcdef"
    assert leader_path(ctx) == nil

    # Visual gets a selection-safe leader trie, not Normal's Buffers group.
    send_keys_sync(ctx, "0vl<SPC>b")
    assert editor_mode(ctx) == :visual
    assert buffer_cursor(ctx) == {0, 1}
    assert leader_path(ctx) == nil

    send_keys_sync(ctx, "<SPC>h")
    assert leader_path(ctx) == ["SPC", "h"]

    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :visual
    assert_document_focus(ctx)
    assert buffer_content(ctx) == "v xabcdef"
    send_keys_sync(ctx, "d")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "xabcdef"
  end

  test "Vim SPC pops one level, consumes a miss, and Escape discards its count" do
    ctx = start_editor(@source)

    send_keys_sync(ctx, "g<SPC>")
    assert leader_path(ctx) == nil
    send_keys_sync(ctx, "2<SPC>he")
    assert leader_path(ctx) == ["SPC", "h", "e"]
    send_keys_sync(ctx, "<BS>")
    assert leader_path(ctx) == ["SPC", "h"]
    send_keys_sync(ctx, "<BS>")
    assert leader_path(ctx) == ["SPC"]
    send_keys_sync(ctx, "b<Esc>j")
    assert buffer_cursor(ctx) == {1, 0}
    assert_document_focus(ctx)

    send_keys_sync(ctx, "<SPC>bi")
    assert editor_mode(ctx) == :normal
    assert_document_focus(ctx)
    assert buffer_content(ctx) == @source

    send_keys_sync(ctx, "<SPC>bb")
    assert_picker_focus(ctx)
    send_keys_sync(ctx, "d<BS>g")
    assert picker_state(ctx).query == "g"
    assert buffer_content(ctx) == @source
    send_keys_sync(ctx, "<Esc>j")
    assert_document_focus(ctx)
    assert buffer_cursor(ctx) == {2, 0}
  end

  test "Ctrl-G dismisses the picker without exiting the interrupted Insert session" do
    ctx = start_editor("alpha")
    send_keys_sync(ctx, "A!")
    send_gui_action_sync(ctx, {:execute_command, "buffer_list"})
    assert_picker_focus(ctx)
    send_keys_sync(ctx, "v<SPC>x")
    assert picker_state(ctx).query == "v x"
    assert buffer_content(ctx) == "alpha!"

    send_keys_sync(ctx, "<C-g>")
    assert_document_focus(ctx)
    assert editor_mode(ctx) == :insert
    send_keys_sync(ctx, "?<Esc>")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "alpha!?"
  end

  test "CUA taps type SPC but held SPC chords leave the selection for the document" do
    ctx = start_editor("alpha", editing_model: :cua)
    space_gesture(ctx, :begin)
    assert buffer_content(ctx) == "alpha"
    space_gesture(ctx, :tap)
    send_keys_sync(ctx, "ivd")
    assert buffer_content(ctx) == " ivdalpha"

    send_keys_sync(ctx, "<C-a>")
    assert editor_mode(ctx) == :visual
    start_cua_leader(ctx, ?h)
    send_keys_sync(ctx, "e<BS>")
    assert leader_path(ctx) == ["SPC", "h"]
    send_keys_sync(ctx, "<BS><BS>")
    assert_document_focus(ctx)
    assert editor_mode(ctx) == :visual
    assert buffer_content(ctx) == " ivdalpha"

    start_cua_leader(ctx, ?b)
    send_keys_sync(ctx, "b")
    assert_picker_focus(ctx)
    send_keys_sync(ctx, "i")
    assert picker_state(ctx).query == "i"
    assert buffer_content(ctx) == " ivdalpha"
    send_keys_sync(ctx, "<Esc>")
    assert_document_focus(ctx)
    assert editor_mode(ctx) == :visual
    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "x"
    refute editor_mode(ctx) == :visual

    start_cua_leader(ctx, ?b)
    send_keys_sync(ctx, "=")
    assert_document_focus(ctx)
    assert buffer_content(ctx) == "x="
  end

  property "Escape or picker dismissal restores Vim input after generated motions and prefixes" do
    fragments = ["h", "j", "k", "l", "gg", "2l", "3h", "vhl<Esc>", "d<Esc>", "i<Esc>"]

    suffixes = [
      {"3", :normal},
      {"g", :normal},
      {"2d2f", :operator_pending},
      {"vi", :visual},
      {"vf", :visual},
      {"2<SPC>he", :normal},
      {"v<SPC>h", :visual},
      {"i", :insert}
    ]

    check all(
            motions <- list_of(member_of(fragments), max_length: 12),
            {suffix, mode} <- member_of(suffixes),
            interrupt <- member_of([:none, :picker]),
            literal <- text(),
            max_runs: 40
          ) do
      ctx = start_editor(@source)
      send_keys_sync(ctx, Enum.join(motions) <> suffix)
      assert editor_mode(ctx) == mode
      assert buffer_content(ctx) == @source

      if interrupt == :picker do
        send_gui_action_sync(ctx, {:execute_command, "buffer_list"})
        assert_picker_focus(ctx)
        send_keys_sync(ctx, literal)
        assert picker_state(ctx).query == literal
        assert buffer_content(ctx) == @source
        send_keys_sync(ctx, "<C-g>")
        resumed_mode = if mode == :operator_pending, do: :normal, else: mode
        assert editor_mode(ctx) == resumed_mode
        assert_document_focus(ctx)

        if resumed_mode != :normal, do: send_keys_sync(ctx, "<Esc>")
      else
        send_keys_sync(ctx, "<Esc><Esc>")
      end

      assert editor_mode(ctx) == :normal
      assert_document_focus(ctx)
      assert buffer_content(ctx) == @source

      # The first command must run exactly once, not inherit a count, be eaten
      # by an abandoned prefix, or go to the picker. Then Insert must take text.
      expected = replace_at(@source, buffer_cursor(ctx), 1, "")
      send_keys_sync(ctx, "x")
      assert buffer_content(ctx) == expected

      expected = replace_at(expected, buffer_cursor(ctx), 0, literal)
      send_keys_sync(ctx, "i" <> literal <> "<Esc>")
      assert buffer_content(ctx) == expected
      assert editor_mode(ctx) == :normal
    end
  end

  property "CUA leader cancellation returns the appropriate key and caret to the document" do
    check all(
            typed <- text(),
            {group, subgroup} <- member_of([{?b, ""}, {?h, "e"}, {?c, "l"}]),
            cancel <- member_of([:escape, :backspace, :miss]),
            tail <- text(),
            max_runs: 40
          ) do
      ctx = start_editor("alpha", editing_model: :cua)
      send_keys_sync(ctx, typed)
      start_cua_leader(ctx, group)
      send_keys_sync(ctx, subgroup)
      path = ["SPC", <<group::utf8>> | String.graphemes(subgroup)]
      assert leader_path(ctx) == path
      assert buffer_content(ctx) == typed <> "alpha"

      passed_through =
        case cancel do
          :backspace ->
            send_keys_sync(ctx, String.duplicate("<BS>", length(path)))
            ""

          :escape ->
            send_keys_sync(ctx, "<Esc>")
            ""

          :miss ->
            send_keys_sync(ctx, "=")
            "="
        end

      assert_document_focus(ctx)
      send_keys_sync(ctx, tail)
      assert buffer_content(ctx) == typed <> passed_through <> tail <> "alpha"
    end
  end

  defp text do
    ["i", "v", "d", "g", "x", "é", "猫"]
    |> member_of()
    |> list_of(min_length: 1, max_length: 6)
    |> map(&Enum.join/1)
  end

  defp replace_at(source, {row, col}, count, replacement) do
    source
    |> String.split("\n")
    |> List.update_at(row, fn line ->
      {before, rest} = String.split_at(line, col)
      {_, after_edit} = String.split_at(rest, count)
      before <> replacement <> after_edit
    end)
    |> Enum.join("\n")
  end

  defp start_cua_leader(ctx, key) do
    space_gesture(ctx, :begin)
    space_gesture(ctx, {:chord, key, 0})
  end

  defp space_gesture(ctx, phase), do: send_gui_action_sync(ctx, {:space_leader_gesture, phase})

  defp leader_path(ctx) do
    case Runtime.state(editor_state(ctx).shell_runtime).whichkey do
      %WhichKey{node: nil} -> nil
      %WhichKey{prefix_keys: keys} -> keys
    end
  end

  defp assert_picker_focus(ctx) do
    assert picker_open?(ctx)
    assert FocusOwner.derive(editor_state(ctx)).surface == :picker
    assert leader_path(ctx) == nil
  end

  defp assert_document_focus(ctx) do
    refute picker_open?(ctx)
    assert FocusOwner.document_keyboard?(editor_state(ctx))
  end
end
