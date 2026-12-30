defmodule Minga.Mode.NormalTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Mode
  alias Minga.Mode.Normal

  defp fresh_state do
    %{
      Mode.initial_state()
      | leader_trie: Defaults.leader_trie(),
        normal_bindings: Defaults.normal_bindings()
    }
  end

  defp handle(key, state \\ fresh_state()), do: Normal.handle_key(key, state)

  describe "mode transitions" do
    test "insert, command, visual, and replace transitions" do
      transition_cases = [
        {{?i, 0}, :insert},
        {{?:, 0}, :command},
        {{?R, 0}, :replace}
      ]

      # ⌥: is retired; eval opens from the leader with SPC ; (docs/design/keys.md).
      refute match?({:transition, :eval, _}, handle({?:, 0x04}))

      for {key, mode} <- transition_cases do
        assert {:transition, ^mode, _state} = handle(key)
      end

      execute_transition_cases = [
        {{?a, 0}, [:move_after_character], :insert},
        {{?A, 0}, [:move_to_line_end, :move_after_character], :insert},
        {{?I, 0}, [:move_to_line_start], :insert},
        {{?o, 0}, [:insert_line_below], :insert},
        {{?O, 0}, [:insert_line_above], :insert},
        {{?s, 0}, [{:delete_chars_at, 1}], :insert},
        {{?S, 0}, [:change_line], :insert},
        {{?C, 0}, [{:delete_motion, :line_end}], :insert}
      ]

      for {key, commands, mode} <- execute_transition_cases do
        assert {:execute_then_transition, ^commands, ^mode, _state} = handle(key)
      end

      assert {:transition, :visual, %{visual_type: :char}} = handle({?v, 0})
      assert {:transition, :visual, %{visual_type: :line}} = handle({?V, 0})

      assert {:transition, :replace, %Minga.Mode.ReplaceState{history: nil}} =
               handle({?R, 0})
    end
  end

  describe "normal commands" do
    test "a scoped single-key command does not hide the shared Normal prefix or its children" do
      for {prefix, child, command, built_in_child, built_in} <- [
            {?g, ?x, :move_down, ?g, :move_to_document_start},
            {?], ?d, :move_down, ?e, :next_diagnostic},
            {?], ?c, :next_git_hunk, ?e, :next_diagnostic}
          ] do
        root = {prefix, 0}

        trie =
          Bindings.new()
          |> Bindings.bind([root], :move_up, "Move up")
          |> Bindings.bind([root, {child, 0}], command, "Configured command")

        state = %{fresh_state() | mode_trie: Minga.Keymap.NormalPrefixes.with_overrides(trie)}

        assert {:continue, pending} = handle(root, state)
        assert {:execute, ^command, _, :discard_count} = handle({child, 0}, pending)
        assert {:execute, ^built_in, _, :discard_count} = handle({built_in_child, 0}, pending)
      end
    end

    test "movement, paste, scrolling, undo, redo, and dot-repeat keys execute commands" do
      cases = [
        {{?h, 0}, :move_left},
        {{?j, 0}, :move_down},
        {{?k, 0}, :move_up},
        {{?l, 0}, :move_right},
        {{?h, 0x04}, :selection_expand},
        {{?l, 0x04}, :selection_shrink},
        {{?j, 0x04}, :nav_next_sibling},
        {{?k, 0x04}, :nav_prev_sibling},
        {{?0, 0}, :move_to_line_start},
        {{?w, 0}, :word_forward},
        {{?b, 0}, :word_backward},
        {{?e, 0}, :word_end},
        {{?$, 0}, :move_to_line_end},
        {{?^, 0}, :move_to_first_non_blank},
        {{?G, 0}, :move_to_document_end},
        {{57_352, 0}, :move_up},
        {{57_353, 0}, :move_down},
        {{57_350, 0}, :move_left},
        {{57_351, 0}, :move_right},
        {{57_352, 0x02}, :move_up},
        {{57_353, 0x01}, :move_down},
        {{?p, 0}, :paste_after},
        {{?P, 0}, :paste_before},
        {{?d, 0x02}, :half_page_down},
        {{?u, 0x02}, :half_page_up},
        {{?f, 0x02}, :page_down},
        {{?b, 0x02}, :page_up},
        {{?u, 0}, :undo},
        {{?z, 0x08}, :undo},
        {{?r, 0x02}, :redo},
        {{?o, 0x02}, :jump_back},
        {{?i, 0x02}, :jump_forward},
        {{9, 0}, :jump_forward},
        {{?D, 0}, {:delete_motion, :line_end}},
        {{?., 0}, {:dot_repeat, nil}}
      ]

      for {key, command} <- cases do
        assert {:execute, ^command, _state} = handle(key)
      end
    end

    test "count prefix accumulates and is passed to operators and dot repeat" do
      {:continue, s1} = handle({?1, 0})
      {:continue, s2} = handle({?2, 0}, s1)
      {:continue, s3} = handle({?3, 0}, s2)
      assert s3.count == 123

      {:continue, ten} = handle({?0, 0}, s1)
      assert ten.count == 10

      {:execute, :move_down, after_move} = handle({?j, 0}, s3)
      assert after_move.count == 123

      for digit <- ?1..?9 do
        {:continue, state} = handle({digit, 0})
        assert state.count == digit - ?0
      end

      {:transition, :operator_pending, %{operator: :delete, op_count: 3}} =
        handle({?d, 0}, handle_count(3))

      {:transition, :operator_pending, %{operator: :indent, op_count: 3}} =
        handle({?>, 0}, handle_count(3))

      {:transition, :operator_pending, %{operator: :dedent, op_count: 3}} =
        handle({?<, 0}, handle_count(3))

      {:execute, {:dot_repeat, 15}, %{count: nil}} = handle({?., 0}, handle_count(15))
    end

    test "counted paste commands keep the count in one command" do
      state = handle_count(2)

      assert {:execute, {:paste_after, 2}, %{count: nil}} = handle({?p, 0}, state)
      assert {:execute, {:paste_before, 2}, %{count: nil}} = handle({?P, 0}, state)
    end

    test "operator entry records operator and distinguishes implicit counts" do
      for {key, operator} <- [
            {?d, :delete},
            {?c, :change},
            {?y, :yank},
            {?>, :indent},
            {?<, :dedent}
          ] do
        {:transition, :operator_pending, state} = handle({key, 0})
        assert state.operator == operator
        assert state.op_count == nil
      end

      refute Map.has_key?(fresh_state(), :pending_shift)
    end

    test "escape and unknown keys clear or preserve the right state" do
      {:continue, counted} = handle({?5, 0})
      {:execute, {:select_register, "\""}, cleared} = handle({27, 0}, counted)
      assert cleared.count == nil
      assert {:execute, {:select_register, "\""}, _} = handle({27, 0})

      assert {:continue, state} = handle({?z, 0})
      assert state.count == nil

      custom = %{count: 3}
      assert {:continue, ^custom} = handle({?z, 0}, custom)
    end
  end

  describe "leader key sequences" do
    test "space starts leader mode, progress advances, and invalid keys cancel" do
      {:execute, {:leader_start, node}, leader_state, :preserve_count} = handle({32, 0})
      assert leader_state.leader_node == node
      assert leader_state.leader_keys == ["SPC"]

      case handle({?f, 0}, leader_state) do
        {:execute, {:leader_progress, sub_node}, progressed, :preserve_count} ->
          assert progressed.leader_node == sub_node
          assert "f" in progressed.leader_keys

        {:execute, [:leader_cancel, _command], progressed, :discard_count} ->
          assert progressed.leader_node == nil
      end

      for {key, count, pending} <- [
            {{?z, 0}, nil, nil},
            {{?Z, 0}, 5, nil},
            {{27, 0}, 3, nil},
            {{27, 0}, nil, :replace}
          ] do
        state = leader_state |> Map.put(:count, count) |> Map.put(:pending, pending)
        {:execute, :leader_cancel, cancelled, :discard_count} = handle(key, state)
        assert cancelled.leader_node == nil
        assert cancelled.leader_keys == []
        assert cancelled.count == nil
      end
    end

    test "SPC SPC executes :project_find_file" do
      {:execute, {:leader_start, _node}, leader_state, :preserve_count} = handle({32, 0})
      {:execute, commands, finished_state, :discard_count} = handle({32, 0}, leader_state)
      assert commands == [:leader_cancel, :project_find_file]
      assert finished_state.leader_node == nil
      assert finished_state.leader_keys == []
    end

    test "space miss inside leader cancels leader and discards count" do
      {:execute, {:leader_start, _node}, leader_state, :preserve_count} = handle({32, 0})

      {:execute, {:leader_progress, p_node}, p_state, :preserve_count} =
        handle({?p, 0}, leader_state)

      assert p_state.leader_node == p_node

      {:execute, :leader_cancel, cancelled, :discard_count} = handle({32, 0}, p_state)
      assert cancelled.leader_node == nil
      assert cancelled.leader_keys == []
      assert cancelled.count == nil
    end

    test "SPC after g prefix cancels prefix without entering leader and resolves prefix trie if bound" do
      {:continue, g_state} = handle({?g, 0})
      assert g_state.prefix_node != nil

      assert {:continue, cancelled} = handle({32, 0}, g_state)
      assert cancelled.leader_node == nil
      assert cancelled.prefix_node == nil

      custom_prefix =
        Minga.Keymap.Bindings.new()
        |> Minga.Keymap.Bindings.bind([{32, 0}], :custom_g_space, "Custom g SPC")

      {:execute, :custom_g_space, finished, _count_policy} =
        handle({32, 0}, %{fresh_state() | prefix_node: custom_prefix, prefix_keys: ["g"]})

      assert finished.leader_node == nil
      assert finished.prefix_node == nil
    end

    test "mark, register, and macro pending states discard count on completion and invalid key" do
      counted = %{fresh_state() | count: 3}

      for {pending_key, char} <- [{?m, ?a}, {?', ?a}, {?`, ?a}, {?@, ?a}] do
        {:continue, pending_state} = handle({pending_key, 0}, counted)
        assert {:execute, _cmd, done} = handle({char, 0}, pending_state)
        assert done.count == nil
        assert done.pending == nil

        {:continue, pending_state2} = handle({pending_key, 0}, counted)
        assert {:continue, cancelled} = handle({?!, 0}, pending_state2)
        assert cancelled.count == nil
        assert cancelled.pending == nil
      end

      macro_pending = %{counted | pending: :macro_register}
      assert {:execute, {:start_macro_recording, "a"}, done} = handle({?a, 0}, macro_pending)
      assert done.count == nil
      assert done.pending == nil

      assert {:continue, cancelled} = handle({?!, 0}, macro_pending)
      assert cancelled.count == nil
      assert cancelled.pending == nil
    end

    test "backspace goes up one leader level, and closes which-key at SPC" do
      {:execute, {:leader_start, root}, at_root, :preserve_count} = handle({32, 0})
      {:execute, {:leader_progress, minga}, at_a, :preserve_count} = handle({?a, 0}, at_root)
      {:execute, {:leader_progress, context}, at_x, :preserve_count} = handle({?x, 0}, at_a)

      assert at_x.leader_node == context
      assert at_x.leader_keys == ["x", "a", "SPC"]

      {:execute, {:leader_progress, ^minga}, back_to_a, :preserve_count} = handle({127, 0}, at_x)
      assert back_to_a.leader_keys == ["a", "SPC"]

      {:execute, {:leader_progress, ^root}, back_to_root, :preserve_count} =
        handle({127, 0}, back_to_a)

      assert back_to_root.leader_keys == ["SPC"]
      assert back_to_root.leader_stack == []

      # The way back down again works from the parent.
      assert {:execute, {:leader_progress, ^minga}, _state, :preserve_count} =
               handle({?a, 0}, back_to_root)

      {:execute, :leader_cancel, closed, :discard_count} = handle({127, 0}, back_to_root)
      assert closed.leader_node == nil
      assert closed.leader_keys == []
    end

    test "2q discards count, SPC prefix descent preserves count, and depth-1 SPC BS cancels even when BS is bound" do
      alias Minga.Keymap.Bindings
      alias Minga.Mode

      # 2q runs :toggle_macro_recording once and discards count.
      counted = handle_count(2)

      assert {:normal, [:toggle_macro_recording], %Mode.State{count: nil, pending: nil}} =
               Mode.process(:normal, {?q, 0}, counted)

      # SPC prefix descent preserves count and depth-1 BS cancels leader even with a BS binding.
      leader =
        Bindings.new()
        |> Bindings.bind([{32, 0}, {?k, 0}], :custom_spc_k, "Custom SPC k")
        |> Bindings.bind([{127, 0}], :bound_bs, "Bound BS")

      leader_state = %{fresh_state() | leader_trie: leader, count: 3}

      {:normal, [{:leader_start, ^leader}], at_root} =
        Mode.process(:normal, {32, 0}, leader_state)

      {:normal, [{:leader_progress, sub_node}], at_spc_spc} =
        Mode.process(:normal, {32, 0}, at_root)

      assert is_map(sub_node)
      assert at_spc_spc.count == 3
      assert [_] = at_spc_spc.leader_stack

      # Depth-1 Backspace from root exits leader and clears count even with {127, 0} bound.
      assert {:normal, [:leader_cancel], after_bs} = Mode.process(:normal, {127, 0}, at_root)
      assert after_bs.leader_node == nil
      assert after_bs.leader_stack == []
      assert after_bs.count == nil
    end

    test "space during a pending find or replace completes it instead of starting leader" do
      for dir <- [:f, :F, :t, :T] do
        {:continue, finding} =
          handle({dir |> Atom.to_string() |> String.to_charlist() |> hd(), 0})

        assert {:execute, {:find_char, ^dir, " ", 1}, after_find} = handle({32, 0}, finding)
        assert after_find.pending == nil
        assert after_find.leader_node == nil
      end

      counted = handle_count(2)
      {:continue, counted_find} = handle({?f, 0}, counted)

      assert {:execute, {:find_char, :f, " ", 2}, after_counted_find} =
               handle({32, 0}, counted_find)

      assert after_counted_find.pending == nil
      assert after_counted_find.count == nil
      assert after_counted_find.leader_node == nil

      {:continue, replacing} = handle({?r, 0})
      assert {:execute, {:replace_char, " ", 1}, after_replace} = handle({32, 0}, replacing)
      assert after_replace.pending == nil
      assert after_replace.leader_node == nil
    end

    test "space during a pending register, mark, or macro wait cancels it instead of starting leader" do
      for trigger <- [?", ?m, ?', ?`, ?@] do
        {:continue, waiting} = handle({trigger, 0})
        assert waiting.pending != nil

        assert {:continue, cancelled} = handle({32, 0}, waiting)
        assert cancelled.pending == nil
        assert cancelled.leader_node == nil
      end

      waiting_macro = %{fresh_state() | pending: :macro_register}
      assert {:continue, cancelled} = handle({32, 0}, waiting_macro)
      assert cancelled.pending == nil
      assert cancelled.leader_node == nil
    end

    test "cancelling pending macro register or replay clears count" do
      for pending <- [:macro_register, :macro_replay], key <- [{27, 0}, {32, 0}, {?!, 0}] do
        state = %{fresh_state() | pending: pending, count: 4}
        assert {:continue, %Minga.Mode.State{pending: nil, count: nil}} = handle(key, state)
      end
    end
  end

  describe "describe-key" do
    test "normal, unbound, escape, and leader describe-key paths" do
      state = %{fresh_state() | describe_key: %Minga.Mode.DescribeKey{}}

      assert {:execute, {:describe_key_result, "j", :move_down, "Move cursor down"},
              %{describe_key: nil}} = handle({?j, 0}, state)

      assert {:execute, {:describe_key_not_found, "Z"}, %{describe_key: nil}} =
               handle({?Z, 0}, state)

      assert {:continue, %{describe_key: nil}} = handle({27, 0}, state)

      {:continue, s1} = handle({32, 0}, state)
      assert s1.describe_key.leader_node != nil
      assert s1.describe_key.keys == ["SPC"]

      {:continue, s2} = handle({?f, 0}, s1)
      assert s2.describe_key.keys == ["f", "SPC"]

      assert {:execute, {:describe_key_result, "SPC f f", :find_file, "Find file"},
              %{describe_key: nil}} = handle({?f, 0}, s2)

      {:continue, leader} = handle({32, 0}, state)

      assert {:execute, {:describe_key_not_found, "SPC z"}, %{describe_key: nil}} =
               handle({?z, 0}, leader)
    end
  end

  defp handle_count(count) do
    count
    |> Integer.to_string()
    |> String.to_charlist()
    |> Enum.reduce(fresh_state(), fn digit, state ->
      {:continue, next_state} = handle({digit, 0}, state)
      next_state
    end)
  end
end
