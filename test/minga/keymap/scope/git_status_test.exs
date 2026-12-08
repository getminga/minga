defmodule Minga.Keymap.Scope.GitStatusTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Scope

  @enter 13
  @escape 27
  @tab 9
  @cmd 0x08
  @ctrl 0x02
  @arrow_up 57_352
  @arrow_down 57_353

  describe "normal mode bindings" do
    test "one-key git actions resolve to their expected commands" do
      assert_expected_commands([
        {{?s, 0}, :git_status_stage},
        {{?u, 0}, :git_status_unstage},
        {{?d, 0}, :git_status_discard},
        {{?S, 0}, :git_status_stage_all},
        {{?U, 0}, :git_status_unstage_all},
        {{?p, 0}, :git_status_open_diff},
        {{?P, 0}, :git_status_push},
        {{?l, 0}, :git_status_pull},
        {{?f, 0}, :git_status_fetch}
      ])
    end

    test "local inspection keys bind only registered commands, while config is always available" do
      registry = Module.concat(__MODULE__, "Commands#{System.unique_integer([:positive])}")
      start_supervised!({Minga.Command.Registry, name: registry})
      context = [command_registry: registry]

      for mode <- [:normal, :cua] do
        assert :not_found = Scope.resolve_key(:git_status, mode, {?L, 0}, context)
        assert :not_found = Scope.resolve_key(:git_status, mode, {?B, 0}, context)
        assert {:command, :open_config} = Scope.resolve_key(:git_status, mode, {?e, 0}, context)
      end

      for command <- [:git_log, :git_blame_line] do
        assert :ok =
                 Minga.Command.Registry.register(
                   registry,
                   command,
                   Atom.to_string(command),
                   &Function.identity/1
                 )
      end

      for mode <- [:normal, :cua] do
        assert {:command, :git_log} = Scope.resolve_key(:git_status, mode, {?L, 0}, context)

        assert {:command, :git_blame_line} =
                 Scope.resolve_key(:git_status, mode, {?B, 0}, context)
      end
    end

    test "Tab toggles section collapse" do
      assert {:command, :git_status_toggle_section} =
               Scope.resolve_key(:git_status, :normal, {@tab, 0})
    end

    test "Enter opens the selected file or runs a clean tree's step, and o only opens" do
      assert {:command, :git_status_activate} =
               Scope.resolve_key(:git_status, :normal, {@enter, 0})

      assert {:command, :git_status_open_file} = Scope.resolve_key(:git_status, :normal, {?o, 0})
    end

    test "q closes the panel" do
      assert {:command, :git_status_close} = Scope.resolve_key(:git_status, :normal, {?q, 0})
    end

    test "Escape closes the panel" do
      assert {:command, :git_status_close} = Scope.resolve_key(:git_status, :normal, {@escape, 0})
    end

    test "cc starts a commit" do
      {:prefix, c_node} = Scope.resolve_key(:git_status, :normal, {?c, 0})
      assert {:command, :git_commit_open} = Scope.resolve_key_in_node(c_node, {?c, 0})
    end

    test "cg generates a commit message" do
      {:prefix, c_node} = Scope.resolve_key(:git_status, :normal, {?c, 0})
      assert {:command, :git_generate_commit_message} = Scope.resolve_key_in_node(c_node, {?g, 0})
    end

    defp assert_expected_commands(pairs) do
      Enum.each(pairs, fn {key, expected_command} ->
        assert {:command, ^expected_command} = Scope.resolve_key(:git_status, :normal, key)
      end)
    end
  end

  describe "cua mode bindings" do
    test "arrow up/down navigate entries" do
      assert {:command, :move_up} = Scope.resolve_key(:git_status, :cua, {@arrow_up, 0})
      assert {:command, :move_down} = Scope.resolve_key(:git_status, :cua, {@arrow_down, 0})
    end

    test "Enter opens file or runs a clean tree's step, and the steps' keys work" do
      assert {:command, :git_status_activate} = Scope.resolve_key(:git_status, :cua, {@enter, 0})

      for {key, command} <- [
            {?P, :git_status_push},
            {?l, :git_status_pull},
            {?f, :git_status_fetch}
          ] do
        assert {:command, ^command} = Scope.resolve_key(:git_status, :cua, {key, 0})
      end
    end

    test "Escape closes panel" do
      assert {:command, :git_status_close} = Scope.resolve_key(:git_status, :cua, {@escape, 0})
    end

    test "s stages file" do
      assert {:command, :git_status_stage} = Scope.resolve_key(:git_status, :cua, {?s, 0})
    end

    test "advertised discard and retry keys resolve in CUA" do
      for {key, command} <- [
            {?d, :git_status_discard},
            {?r, :git_status_retry}
          ] do
        assert {:command, ^command} = Scope.resolve_key(:git_status, :cua, {key, 0})
      end
    end

    test "Cmd+C and Ctrl+C start commit" do
      assert {:command, :git_commit_open} =
               Scope.resolve_key(:git_status, :cua, {?c, @cmd})

      assert {:command, :git_commit_open} =
               Scope.resolve_key(:git_status, :cua, {?c, @ctrl})
    end

    test "Ctrl+S falls through to global save handler" do
      assert :not_found = Scope.resolve_key(:git_status, :cua, {?s, @ctrl})
    end
  end
end
