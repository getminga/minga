defmodule Minga.Mode.VisualTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Mode
  alias Minga.Mode.Normal
  alias Minga.Mode.Visual
  alias Minga.Mode.VisualState

  defp visual_state(anchor \\ {0, 0}, type \\ :char),
    do: %VisualState{visual_anchor: anchor, visual_type: type}

  describe "entering and leaving visual mode" do
    test "v and V enter visual variants, display correctly, and round-trip out" do
      assert {:visual, [], %VisualState{visual_type: :char, visual_anchor: {0, 0}}} =
               Mode.process(:normal, {?v, 0}, Mode.initial_state())

      assert {:transition, :visual, %VisualState{visual_type: :char, visual_anchor: {0, 0}}} =
               Normal.handle_key({?v, 0}, Mode.initial_state())

      assert {:visual, [], %VisualState{visual_type: :line} = line_state} =
               Mode.process(:normal, {?V, 0}, Mode.initial_state())

      assert {:transition, :visual, %VisualState{visual_type: :line}} =
               Normal.handle_key({?V, 0}, Mode.initial_state())

      assert Mode.display(:visual, %VisualState{visual_type: :line}) == "-- VISUAL LINE --"
      assert Mode.display(:visual, %{visual_type: :char}) == "-- VISUAL --"
      assert Mode.display(:visual) == "-- VISUAL --"

      assert {:normal, [], _state} = Mode.process(:visual, {27, 0}, visual_state())
      assert {:transition, :normal, _state} = Visual.handle_key({27, 4}, line_state)
    end

    test "movement, structural navigation, scrolling, and arrows stay in visual mode and preserve anchor" do
      cases = [
        {{?h, 0}, :move_left},
        {{?j, 0}, :move_down},
        {{?k, 0}, :move_up},
        {{?l, 0}, :move_right},
        {{?h, 0x04}, :nav_parent},
        {{?l, 0x04}, :nav_first_child},
        {{?j, 0x04}, :nav_next_sibling},
        {{?k, 0x04}, :nav_prev_sibling},
        {{?w, 0}, :word_forward},
        {{?b, 0}, :word_backward},
        {{?e, 0}, :word_end},
        {{?d, 0x02}, :half_page_down},
        {{?u, 0x02}, :half_page_up},
        {{?f, 0x02}, :page_down},
        {{?b, 0x02}, :page_up},
        {{57_352, 0}, :move_up},
        {{57_353, 0}, :move_down},
        {{57_350, 0}, :move_left},
        {{57_351, 0}, :move_right}
      ]

      for {key, command} <- cases do
        assert {:execute, ^command, _state} = Visual.handle_key(key, visual_state({1, 2}))

        assert {:visual, [^command], %VisualState{visual_anchor: {1, 2}}} =
                 Mode.process(:visual, key, visual_state({1, 2}))
      end
    end
  end

  describe "selection operators" do
    test "delete, change, yank, indent, and dedent emit selection commands and transition appropriately" do
      cases = [
        {?d, :normal, [:delete_visual_selection]},
        {?x, :normal, [:delete_visual_selection]},
        {?c, :insert, [:change_visual_selection]},
        {?y, :normal, [:yank_visual_selection]},
        {?>, :normal, [:indent_visual_selection]},
        {?<, :normal, [:dedent_visual_selection]}
      ]

      for {key, mode, commands} <- cases do
        assert {:execute_then_transition, ^commands, ^mode, returned_state} =
                 Visual.handle_key({key, 0}, visual_state({2, 0}, :line))

        assert returned_state == Mode.initial_state()
        assert {^mode, ^commands, _state} = Mode.process(:visual, {key, 0}, visual_state())
      end

      assert Visual.handle_key({?x, 0}, visual_state()) ==
               Visual.handle_key({?d, 0}, visual_state())
    end

    test "unknown and modified keys continue without mutating state" do
      state = visual_state({2, 5}, :line)
      assert {:continue, ^state} = Visual.handle_key({?z, 0}, state)
      assert {:continue, ^state} = Visual.handle_key({?q, 0}, state)
      assert {:continue, ^state} = Visual.handle_key({?x, 2}, state)
    end
  end

  describe "buffer selection behavior" do
    test "characterwise selection deletes and yanks inclusive ranges" do
      {:ok, buf} = BufferProcess.start_link(content: "hello world\nfoo bar")
      BufferProcess.move_to(buf, {0, 4})

      assert BufferProcess.text_between_inclusive(buf, {0, 0}, BufferProcess.cursor(buf)) ==
               "hello"

      BufferProcess.delete_range(buf, {0, 0}, BufferProcess.cursor(buf))
      assert BufferProcess.content(buf) == " world\nfoo bar"
    end

    test "linewise selection deletes line ranges and reads joined content" do
      {:ok, buf} = BufferProcess.start_link(content: "line one\nline two\nline three")
      assert BufferProcess.content_on_lines(buf, 0, 1) == "line one\nline two"

      BufferProcess.delete_lines(buf, 1, 1)
      assert BufferProcess.content(buf) == "line one\nline three"

      BufferProcess.delete_lines(buf, 0, 1)
      assert BufferProcess.content(buf) == ""
    end
  end

  describe "wrapping selections" do
    test "paired delimiter keys wrap visual selections" do
      cases = [
        {?(, "(", ")"},
        {?[, "[", "]"},
        {?", "\"", "\""},
        {?', "'", "'"},
        {?`, "`", "`"}
      ]

      for {key, left, right} <- cases do
        assert {:execute_then_transition, [{:wrap_visual_selection, ^left, ^right}], :normal,
                _state} =
                 Visual.handle_key({key, 0}, visual_state())
      end
    end
  end

  describe "pending_g and text_object_modifier precedence and cancellation" do
    test "g prefix completes gg, gc, g. and cancels cleanly on Escape or unrelated keys" do
      {:continue, pending_g} = Visual.handle_key({?g, 0}, visual_state())
      assert pending_g.pending_g == true

      assert {:execute, :move_to_document_start, %VisualState{pending_g: false}} =
               Visual.handle_key({?g, 0}, pending_g)

      assert {:execute_then_transition, [:comment_visual_selection], :normal, %Mode.State{}} =
               Visual.handle_key({?c, 0}, pending_g)

      assert {:execute, :act_menu, %VisualState{pending_g: false}} =
               Visual.handle_key({?., 0}, pending_g)

      assert {:continue, %VisualState{pending_g: false} = after_esc} =
               Visual.handle_key({27, 0}, pending_g)

      assert {:transition, :normal, %Mode.State{}} = Visual.handle_key({27, 0}, after_esc)

      for key <- [{?x, 0}, {?j, 0}, {?d, 0}, {?i, 0}, {?a, 0}, {?w, 0}] do
        assert {:continue, %VisualState{pending_g: false} = cleared} =
                 Visual.handle_key(key, pending_g)

        assert {:execute, :move_down, _} = Visual.handle_key({?j, 0}, cleared)
      end
    end

    test "text_object_modifier cancels cleanly on Escape or unrelated keys without leaking motions or operators" do
      for prefix <- [?i, ?a] do
        {:continue, pending_mod} = Visual.handle_key({prefix, 0}, visual_state())
        assert pending_mod.text_object_modifier in [:inner, :around]

        assert {:continue, %VisualState{text_object_modifier: nil} = after_esc} =
                 Visual.handle_key({27, 0}, pending_mod)

        assert {:transition, :normal, %Mode.State{}} = Visual.handle_key({27, 0}, after_esc)

        for key <- [{?x, 0}, {?j, 0}, {?d, 0}, {?y, 0}, {?g, 0}, {?i, 0}, {?z, 0}] do
          assert {:continue, %VisualState{text_object_modifier: nil} = cleared} =
                   Visual.handle_key(key, pending_mod)

          assert {:execute, :move_down, _} = Visual.handle_key({?j, 0}, cleared)
        end
      end
    end
  end

  describe "visual leader walk, digits, find-char, and mode_trie precedence" do
    test "SPC descends visual leader_trie, Backspace pops stack preserving count, and Esc cancels" do
      root =
        Minga.Keymap.Bindings.new()
        |> Minga.Keymap.Bindings.bind([{?a, 0}, {?k, 0}], :keep_minga_change, "Keep")

      state = %{visual_state() | leader_trie: root, count: 3}

      assert {:execute, {:leader_start, ^root}, s_root, :preserve_count} =
               Visual.handle_key({32, 0}, state)

      assert {:execute, {:leader_progress, a_node}, s1, :preserve_count} =
               Visual.handle_key({?a, 0}, s_root)

      assert s1.leader_node == a_node
      assert s1.leader_stack == [root]
      assert s1.count == 3

      assert {:execute, {:leader_progress, ^root}, back_to_root, :preserve_count} =
               Visual.handle_key({127, 0}, s1)

      assert back_to_root.leader_stack == []
      assert back_to_root.count == 3

      # Depth 1 -> 0 Backspace exits leader and clears count.
      assert {:execute, :leader_cancel, exited_bs} = Visual.handle_key({127, 0}, back_to_root)
      assert exited_bs.leader_node == nil
      assert exited_bs.leader_stack == []
      assert exited_bs.count == nil

      assert {:execute, :leader_cancel, cancelled} = Visual.handle_key({27, 0}, back_to_root)
      assert cancelled.leader_node == nil
      assert cancelled.leader_stack == []
      assert cancelled.count == nil

      # Miss inside leader discards count too
      assert {:execute, :leader_cancel, missed} = Visual.handle_key({?z, 0}, s1)
      assert missed.leader_node == nil
      assert missed.count == nil
    end

    test "digits build counts, leading 0 moves to line start, and f/t find-char cancels on Esc" do
      assert {:execute, :move_to_line_start, _} = Visual.handle_key({?0, 0}, visual_state())

      {:continue, s2} = Visual.handle_key({?2, 0}, visual_state())
      {:continue, s20} = Visual.handle_key({?0, 0}, s2)
      assert s20.count == 20

      {:continue, find_state} = Visual.handle_key({?f, 0}, s20)
      assert find_state.pending_find == :f

      assert {:execute, {:find_char, :f, "a", 20}, done_find} =
               Visual.handle_key({?a, 0}, find_state)

      assert done_find.pending_find == nil
      assert done_find.count == nil

      {:continue, cancelled_find} = Visual.handle_key({27, 0}, find_state)
      assert cancelled_find.pending_find == nil
      assert cancelled_find.count == nil
    end

    test "mutual exclusion clears sub-pending and mode_trie yields when sub-pending is active" do
      trie =
        Minga.Keymap.Bindings.new()
        |> Minga.Keymap.Bindings.bind([{?i, 0}], :custom_vi, "Custom vi")

      clean = %{visual_state() | mode_trie: trie, count: 3}

      assert {:execute, :custom_vi, ^clean, :preserve_count} = Visual.handle_key({?i, 0}, clean)

      assert {:visual, [:custom_vi], %VisualState{count: 3}} =
               Mode.process(:visual, {?i, 0}, clean)

      g_state = %{clean | pending_g: true}

      assert {:continue, %VisualState{pending_g: false, text_object_modifier: nil}} =
               Visual.handle_key({?i, 0}, g_state)
    end

    test "multi-key mode_trie traverses prefix_node, preserves count, and cleans up on Esc/miss/clear_pending" do
      trie =
        Minga.Keymap.Bindings.new()
        |> Minga.Keymap.Bindings.bind([{?,, 0}, {?w, 0}], :custom_visual_multi, "Custom multi")
        |> Minga.Keymap.Bindings.bind([{?g, 0}, {?x, 0}], :custom_visual_gx, "Custom gx")

      counted = %{visual_state() | mode_trie: trie, count: 4}

      assert {:continue, %VisualState{prefix_node: sub, count: 4} = after_comma} =
               Visual.handle_key({?,, 0}, counted)

      assert is_map(sub)

      assert {:visual, [:custom_visual_multi], %VisualState{prefix_node: nil, count: 4}} =
               Mode.process(:visual, {?w, 0}, after_comma)

      # Escape cancels unfinished prefix_node and clears count without exiting Visual.
      assert {:continue, %VisualState{prefix_node: nil, count: nil} = after_esc} =
               Visual.handle_key({27, 0}, after_comma)

      assert {:transition, :normal, %Mode.State{}} = Visual.handle_key({27, 0}, after_esc)

      # Unmatched key cancels prefix_node and clears count without leaking Visual operators.
      assert {:continue, %VisualState{prefix_node: nil, count: nil}} =
               Visual.handle_key({?d, 0}, after_comma)

      # Mode.clear_pending/1 clears prefix_node while preserving visual anchor/type.
      cleared = Mode.clear_pending(after_comma)
      assert cleared.prefix_node == nil
      assert cleared.count == nil
      assert cleared.visual_anchor == counted.visual_anchor
    end
  end
end
