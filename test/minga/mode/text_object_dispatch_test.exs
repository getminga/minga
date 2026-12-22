defmodule Minga.Mode.TextObjectDispatchTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Mode.OperatorPending
  alias Minga.Mode.OperatorPendingState
  alias Minga.Mode.Visual
  alias Minga.Mode.VisualState

  test "inner and around prefixes resolve the same objects but keep mode-specific transitions" do
    objects = [
      {?w, :word},
      {?p, :paragraph},
      {?s, :sentence},
      {?", {:quote, "\""}},
      {?', {:quote, "'"}},
      {?(, {:paren, "(", ")"}},
      {?), {:paren, "(", ")"}},
      {?[, {:paren, "[", "]"}},
      {?], {:paren, "[", "]"}},
      {?{, {:paren, "{", "}"}},
      {?}, {:paren, "{", "}"}},
      {?f, {:structural, :function}},
      {?c, {:structural, :class}},
      {?a, {:structural, :parameter}},
      {?b, {:structural, :block}}
    ]

    for {prefix, modifier} <- [{?i, :inner}, {?a, :around}], {key, object} <- objects do
      visual = %VisualState{visual_anchor: {4, 7}, visual_type: :char}
      assert {:continue, selecting} = Visual.handle_key({prefix, 0}, visual)

      assert {:execute, [{:visual_text_object, ^modifier, ^object}], ^visual} =
               Visual.handle_key({key, 0}, selecting)

      for {operator, command, next_mode} <- [
            {:delete, :delete_text_object, :normal},
            {:change, :change_text_object, :insert},
            {:yank, :yank_text_object, :normal}
          ] do
        pending = %OperatorPendingState{operator: operator, op_count: 3}
        assert {:continue, selecting} = OperatorPending.handle_key({prefix, 0}, pending)

        operator_object = if {modifier, object} == {:around, :word}, do: {:word, 3}, else: object

        assert {:execute_then_transition, [{^command, ^modifier, ^operator_object}], ^next_mode,
                _state} = OperatorPending.handle_key({key, 0}, selecting)
      end
    end
  end

  test "non-text-object keys after i or a cancel cleanly in OperatorPending" do
    pending = %OperatorPendingState{operator: :delete, op_count: 1, text_object_modifier: :inner}

    for key <- [{?2, 0}, {?e, 0}, {?f, 0x02}, {?z, 0}, {27, 0}] do
      assert {:transition, :normal, %Minga.Mode.State{}} =
               OperatorPending.handle_key(key, pending)
    end
  end

  test "non-text-object keys after i or a clear text_object_modifier in Visual instead of running motions or operators" do
    trie = Bindings.bind(Bindings.new(), [{?z, 0}], :word_end, "Move to word end")
    state = %VisualState{visual_anchor: {0, 0}, visual_type: :char, mode_trie: trie}
    assert {:continue, selecting} = Visual.handle_key({?i, 0}, state)

    for key <- [{?g, 0}, {?d, 0}, {?z, 0}, {?`, 0}] do
      assert {:continue, %VisualState{text_object_modifier: nil}} =
               Visual.handle_key(key, selecting)
    end
  end
end
