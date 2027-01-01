defmodule Minga.Keymap.ScopeTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope

  describe "module_for/1" do
    test "returns Editor module for :editor" do
      assert Scope.module_for(:editor) == Minga.Keymap.Scope.Editor
    end

    test "returns Agent module for :agent" do
      assert Scope.module_for(:agent) == Minga.Keymap.Scope.Agent
    end

    test "returns FileTree module for :file_tree" do
      assert Scope.module_for(:file_tree) == Minga.Keymap.Scope.FileTree
    end

    test "returns nil for unknown scope" do
      assert Scope.module_for(:bogus) == nil
    end
  end

  describe "all_scopes/0" do
    test "returns retained built-in scopes" do
      scopes = Scope.all_scopes()
      assert :editor in scopes
      assert :agent in scopes
      assert :file_tree in scopes
    end
  end

  describe "resolve_key/4 with :editor scope" do
    test "always returns :not_found (editor scope is pass-through)" do
      assert Scope.resolve_key(:editor, :normal, {?j, 0}) == :not_found
      assert Scope.resolve_key(:editor, :insert, {?a, 0}) == :not_found
    end
  end

  test "sibling bindings resolve only in the peek inspector, not in its composer" do
    for {key, command} <- [{?], :subagent_peek_next}, {?[, :subagent_peek_previous}] do
      assert {:prefix, prefix} = Scope.resolve_key(:subagent_peek, :normal, {key, 0})
      assert {:command, ^command} = Bindings.lookup(prefix, {key, 0})
      assert :not_found = Scope.resolve_key(:subagent_peek, :insert, {key, 0})
      assert :not_found = Scope.resolve_key(:editor, :normal, {key, 0})
    end
  end

  describe "resolve_key/4 with :agent scope" do
    test "j returns :not_found (handled by Mode FSM)" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?j, 0})
    end

    test "k returns :not_found (handled by Mode FSM)" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?k, 0})
    end

    test "Ctrl+D returns :not_found (handled by Mode FSM)" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?d, 0x02})
    end

    test "G returns :not_found (handled by Mode FSM)" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?G, 0})
    end

    test "g is a prefix in normal mode" do
      assert {:prefix, _node} = Scope.resolve_key(:agent, :normal, {?g, 0})
    end

    test "gg resolves to agent_nav_top via prefix walk" do
      {:prefix, g_node} = Scope.resolve_key(:agent, :normal, {?g, 0})
      assert {:command, :agent_nav_top} = Scope.resolve_key_in_node(g_node, {?g, 0})
    end

    test "gf selects completed step sources and go reads retained tool output only in transcript Normal" do
      {:prefix, g_node} = Scope.resolve_key(:agent, :normal, {?g, 0})

      assert {:command, :agent_open_transcript_source} =
               Scope.resolve_key_in_node(g_node, {?f, 0})

      assert {:command, :agent_read_retained_output} =
               Scope.resolve_key_in_node(g_node, {?o, 0})

      for mode <- [:input_normal, :insert, :visual, :cua] do
        assert :not_found = Scope.resolve_key(:agent, mode, {?g, 0})
      end

      assert :not_found = Scope.resolve_key(:editor, :normal, {?g, 0})
    end

    test "z is a prefix in normal mode" do
      assert {:prefix, _node} = Scope.resolve_key(:agent, :normal, {?z, 0})
    end

    test "za toggles focused rail, zA toggles all collapse, and stale fold keys are absent" do
      {:prefix, z_node} = Scope.resolve_key(:agent, :normal, {?z, 0})

      assert {:command, :agent_toggle_focused_rail} = Scope.resolve_key_in_node(z_node, {?a, 0})
      assert {:command, :agent_toggle_all_collapse} = Scope.resolve_key_in_node(z_node, {?A, 0})

      for key <- [?o, ?c, ?M, ?R] do
        assert :not_found = Scope.resolve_key_in_node(z_node, {key, 0})
      end
    end

    test "RET resolves to agent_activate_focused in normal mode" do
      assert {:command, :agent_activate_focused} = Scope.resolve_key(:agent, :normal, {13, 0})
    end

    test "o is not a built-in agent collapse alias" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?o, 0})
    end

    test "] is a prefix in normal mode and ]c / [c navigate code blocks" do
      assert {:prefix, right_node} = Scope.resolve_key(:agent, :normal, {?], 0})
      assert {:command, :agent_next_code_block} = Scope.resolve_key_in_node(right_node, {?c, 0})

      assert {:prefix, left_node} = Scope.resolve_key(:agent, :normal, {?[, 0})
      assert {:command, :agent_prev_code_block} = Scope.resolve_key_in_node(left_node, {?c, 0})
    end

    test "y resolves to agent_copy_code_block in normal mode" do
      assert {:command, :agent_copy_code_block} = Scope.resolve_key(:agent, :normal, {?y, 0})
    end

    test "Y resolves to agent_copy_message in normal mode" do
      assert {:command, :agent_copy_message} = Scope.resolve_key(:agent, :normal, {?Y, 0})
    end

    test "q resolves to agent_close in normal mode" do
      assert {:command, :agent_close} = Scope.resolve_key(:agent, :normal, {?q, 0})
    end

    test "/ is not bound in agent scope (falls through to standard vim search)" do
      assert :not_found = Scope.resolve_key(:agent, :normal, {?/, 0})
    end

    test "? resolves to agent_toggle_help in normal mode" do
      assert {:command, :agent_toggle_help} = Scope.resolve_key(:agent, :normal, {??, 0})
    end

    test "ESC resolves to agent_input_to_normal in insert mode" do
      assert {:command, :agent_input_to_normal} = Scope.resolve_key(:agent, :insert, {27, 0})
    end

    test "Enter sends (or queues while Minga works) from insert mode and input-normal" do
      assert {:command, :agent_send_or_queue} = Scope.resolve_key(:agent, :insert, {13, 0})

      assert {:command, :agent_send_or_queue} =
               Scope.resolve_key(:agent, :input_normal, {13, 0})
    end

    test "with :chat_enter_sends off, Enter adds a newline in insert mode" do
      assert {:command, :agent_insert_newline} =
               Scope.resolve_key(:agent, :insert, {13, 0}, chat_enter_sends: false)
    end

    test "Backspace resolves to agent_input_backspace in insert mode" do
      assert {:command, :agent_input_backspace} = Scope.resolve_key(:agent, :insert, {127, 0})
    end

    test "Ctrl+C resolves to agent_ctrl_c in insert mode" do
      assert {:command, :agent_ctrl_c} = Scope.resolve_key(:agent, :insert, {?c, 0x02})
    end

    test "unknown key returns :not_found in normal mode" do
      # tilde is not bound
      assert :not_found = Scope.resolve_key(:agent, :normal, {?~, 0})
    end

    test "normal-mode keys don't resolve in insert mode" do
      # j is bound in normal but not insert
      assert :not_found = Scope.resolve_key(:agent, :insert, {?j, 0})
    end
  end

  describe "resolve_key/4 with :file_tree scope" do
    test "Enter resolves to tree_open_or_toggle" do
      assert {:command, :tree_open_or_toggle} = Scope.resolve_key(:file_tree, :normal, {13, 0})
    end

    test "l resolves to tree_expand" do
      assert {:command, :tree_expand} = Scope.resolve_key(:file_tree, :normal, {?l, 0})
    end

    test "h resolves to tree_collapse" do
      assert {:command, :tree_collapse} = Scope.resolve_key(:file_tree, :normal, {?h, 0})
    end

    test "H resolves to tree_toggle_hidden" do
      assert {:command, :tree_toggle_hidden} = Scope.resolve_key(:file_tree, :normal, {?H, 0})
    end

    test "q resolves to tree_close" do
      assert {:command, :tree_close} = Scope.resolve_key(:file_tree, :normal, {?q, 0})
    end

    test "unknown key returns :not_found" do
      assert :not_found = Scope.resolve_key(:file_tree, :normal, {?x, 0})
    end
  end

  describe "resolve_key/4 with unknown scope" do
    test "returns :not_found" do
      assert :not_found = Scope.resolve_key(:nonexistent, :normal, {?j, 0})
    end
  end

  describe "behaviour contract" do
    for {scope_name, mod} <- [
          editor: Minga.Keymap.Scope.Editor,
          agent: Minga.Keymap.Scope.Agent,
          file_tree: Minga.Keymap.Scope.FileTree
        ] do
      test "#{mod} implements name/0 returning #{scope_name}" do
        assert unquote(mod).name() == unquote(scope_name)
      end

      test "#{mod} implements display_name/0 returning a string" do
        assert is_binary(unquote(mod).display_name())
      end

      test "#{mod} implements keymap/2 returning a trie node" do
        assert %Bindings.Node{} = unquote(mod).keymap(:normal, [])
        assert %Bindings.Node{} = unquote(mod).keymap(:insert, [])
      end

      test "#{mod} implements shared_keymap/0 returning a trie node" do
        assert %Bindings.Node{} = unquote(mod).shared_keymap()
      end
    end
  end

  describe "help_groups/2" do
    test "agent chat help includes navigation instructions" do
      groups = Scope.help_groups(:agent, :chat)
      assert {"Navigation", bindings} = List.keyfind(groups, "Navigation", 0)
      assert Enum.any?(bindings, fn {key, _desc} -> key == "j / k" end)
    end

    test "composer Help names each turn action with its existing key and outcome" do
      assert [{"Composer", bindings} | _] = Scope.help_groups(:agent, :chat)

      for {key, action} <- [
            {"Enter", "Send"},
            {"Ctrl+Enter", "Steer"},
            {"Enter", "Queue Next"},
            {"SPC a s (Normal)", "Stop"},
            {"Enter", "Continue"}
          ] do
        assert Enum.any?(bindings, fn {keys, description} ->
                 String.contains?(keys, key) and String.starts_with?(description, action)
               end)
      end
    end

    test "agent chat help advertises focused-rail toggle and all-toggle collapse bindings" do
      groups = Scope.help_groups(:agent, :chat)

      {"Fold / Collapse", fold_bindings} =
        Enum.find(groups, fn {category, _} -> category == "Fold / Collapse" end)

      all_bindings = Enum.flat_map(groups, fn {_category, bindings} -> bindings end)

      assert [
               {"za / Enter", "Toggle focused activity rail"},
               {"zA", "Toggle all collapsible blocks"}
             ] = fold_bindings

      removed_descriptions = [
        "Toggle collapse " <> "at cursor",
        "Collapse " <> "all",
        "Expand " <> "all",
        "Next / prev " <> "message",
        "Next / prev " <> "tool call"
      ]

      refute Enum.any?(all_bindings, fn {key, desc} ->
               key in ["o / za", "zM", "zR", "]m / [m", "]t / [t"] or
                 desc in removed_descriptions
             end)
    end

    test "editor scope returns empty help" do
      assert [] = Scope.help_groups(:editor, :default)
    end

    test "file_tree scope returns help with tree bindings" do
      groups = Scope.help_groups(:file_tree, :default)
      assert [_ | _] = groups
      all_bindings = Enum.flat_map(groups, fn {_cat, bindings} -> bindings end)
      assert Enum.any?(all_bindings, fn {key, _desc} -> key == "Enter" end)
    end

    test "unknown scope returns empty help" do
      assert [] = Scope.help_groups(:nonexistent, :default)
    end

    test "all help groups have {string, string} binding entries" do
      for scope <- Scope.all_scopes() do
        groups = Scope.help_groups(scope, :default)

        for {category, bindings} <- groups do
          assert is_binary(category), "category should be string in #{scope}"

          for {key, desc} <- bindings do
            assert is_binary(key), "key should be string in #{scope}/#{category}"
            assert is_binary(desc), "desc should be string in #{scope}/#{category}"
          end
        end
      end
    end

    test "every key listed in Agent Help resolves to a working binding in Scope.Agent, Defaults, or Input" do
      alias Minga.Keymap.Defaults

      groups = Scope.help_groups(:agent, :chat)
      entries = Enum.flat_map(groups, fn {cat, bindings} -> Enum.map(bindings, &{cat, &1}) end)

      # Navigation / Fold / Jump / Copy / View / Agent normal-mode entries
      normal_checks = [
        {"gg / G",
         fn ->
           {:prefix, g} = Scope.resolve_key(:agent, :normal, {?g, 0})
           Scope.resolve_key_in_node(g, {?g, 0})
         end, :agent_nav_top},
        {"za / Enter",
         fn ->
           {:prefix, z} = Scope.resolve_key(:agent, :normal, {?z, 0})
           Scope.resolve_key_in_node(z, {?a, 0})
         end, :agent_toggle_focused_rail},
        {"zA",
         fn ->
           {:prefix, z} = Scope.resolve_key(:agent, :normal, {?z, 0})
           Scope.resolve_key_in_node(z, {?A, 0})
         end, :agent_toggle_all_collapse},
        {"]c / [c (next)",
         fn ->
           {:prefix, r} = Scope.resolve_key(:agent, :normal, {?], 0})
           Scope.resolve_key_in_node(r, {?c, 0})
         end, :agent_next_code_block},
        {"]c / [c (prev)",
         fn ->
           {:prefix, l} = Scope.resolve_key(:agent, :normal, {?[, 0})
           Scope.resolve_key_in_node(l, {?c, 0})
         end, :agent_prev_code_block},
        {"gf",
         fn ->
           {:prefix, g} = Scope.resolve_key(:agent, :normal, {?g, 0})
           Scope.resolve_key_in_node(g, {?f, 0})
         end, :agent_open_transcript_source},
        {"gb",
         fn ->
           {:prefix, g} = Scope.resolve_key(:agent, :normal, {?g, 0})
           Scope.resolve_key_in_node(g, {?b, 0})
         end, :agent_provenance_return},
        {"y", fn -> Scope.resolve_key(:agent, :normal, {?y, 0}) end, :agent_copy_code_block},
        {"Y", fn -> Scope.resolve_key(:agent, :normal, {?Y, 0}) end, :agent_copy_message},
        {"i", fn -> Scope.resolve_key(:agent, :normal, {?i, 0}) end, :agent_focus_input},
        {"a", fn -> Scope.resolve_key(:agent, :normal, {?a, 0}) end, :agent_focus_input},
        {"s", fn -> Scope.resolve_key(:agent, :normal, {?s, 0}) end, :agent_session_switcher},
        {"Tab", fn -> Scope.resolve_key(:agent, :normal, {9, 0}) end, :agent_switch_focus},
        {"q", fn -> Scope.resolve_key(:agent, :normal, {?q, 0}) end, :agent_close},
        {"Esc", fn -> Scope.resolve_key(:agent, :normal, {27, 0}) end, :agent_dismiss_or_noop},
        {"?", fn -> Scope.resolve_key(:agent, :normal, {??, 0}) end, :agent_toggle_help}
      ]

      for {label, resolver, expected_cmd} <- normal_checks do
        assert {:command, ^expected_cmd} = resolver.(),
               "expected #{label} to resolve to #{expected_cmd}"
      end

      # Localleader (SPC m ...) entries listed in Help
      localleader = Minga.Keymap.Scope.Agent.localleader_keymap([])

      for {key_char, expected_cmd} <- [
            {?m, :agent_pick_model},
            {?t, :agent_pick_thinking},
            {?r, :agent_session_rename},
            {?a, :agent_session_archive},
            {?p, :agent_move_to_project},
            {?k, :agent_checklist},
            {?q, :agent_queued_inputs},
            {?h, :agent_retained_history},
            {?l, :agent_start_session_picker},
            {?x, :agent_stop_session}
          ] do
        assert {:command, ^expected_cmd} = Bindings.lookup(localleader, {key_char, 0})
      end

      # Leader (SPC ...) entries listed in Help
      leader = Defaults.leader_trie()

      for {seq, expected_cmd} <- [
            {[{?a, 0}, {?a, 0}], :agent_session_history},
            {[{?', 0}], :agent_session_history},
            {[{?a, 0}, {?n, 0}], :agent_new_session},
            {[{?a, 0}, {?s, 0}], :agent_abort},
            {[{?f, 0}, {?o, 0}], :remote_find_file}
          ] do
        assert {:command, ^expected_cmd, _} = Bindings.lookup_sequence(leader, seq)
      end

      # Search entry accurately names transcript search, not buffer search
      assert {"Navigation", nav_bindings} = List.keyfind(groups, "Navigation", 0)
      assert {"/", "Search transcript"} in nav_bindings
      assert {"n / N", "Next / prev search result"} in nav_bindings

      # No stale Ctrl-c under Agent group (only under Composer where it works)
      assert {"Agent", agent_bindings} = List.keyfind(groups, "Agent", 0)
      refute Enum.any?(agent_bindings, fn {k, _} -> k == "Ctrl-c" end)
      assert Enum.any?(entries, fn {cat, {k, _}} -> cat == "Jump" and k == "]c / [c" end)
    end
  end
end
