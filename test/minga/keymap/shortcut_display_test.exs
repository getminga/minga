defmodule Minga.Keymap.ShortcutDisplayTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Keymap.Scope
  alias Minga.Keymap.ShortcutDisplay

  @desktop_scopes [:editor, :agent, :file_tree, :git_status]
  @non_macos_platforms [:gtk4, :tui, :web, :headless]

  describe "vim editing model" do
    test "resolves default leader bindings from the live trie" do
      trie = Defaults.leader_trie()

      assert ShortcutDisplay.format(trie, :find_file, :vim, :macos) == "SPC f f"
      assert ShortcutDisplay.format(trie, :project_find_file, :vim, :macos) == "SPC SPC"
      assert ShortcutDisplay.format(trie, :project_new, :vim, :macos) == "SPC p n"
      assert ShortcutDisplay.format(trie, :project_switch, :vim, :macos) == "SPC p p"
      assert ShortcutDisplay.format(trie, :project_add, :vim, :macos) == "SPC p a"
      assert ShortcutDisplay.format(trie, :agent_session_history, :vim, :macos) == "SPC '"
      assert ShortcutDisplay.format(trie, :toggle_file_tree, :vim, :gtk4) == "SPC o p"
      assert ShortcutDisplay.format(trie, :task_review, :vim, :tui) == "SPC a r"
      assert ShortcutDisplay.format(trie, :git_status, :vim, :macos) == ""
    end

    test "honors user-remapped leader tries and nil trie" do
      remapped =
        Defaults.leader_trie()
        |> Bindings.bind([{?p, 0}, {?n, 0}], :other_command, "Other")
        |> Bindings.bind([{?n, 0}, {?p, 0}], :project_new, "New project")
        |> Bindings.bind([{?g, 0}, {?g, 0}], :git_status, "Git status")

      assert ShortcutDisplay.format(remapped, :project_new, :vim, :macos) == "SPC n p"
      assert ShortcutDisplay.format(remapped, :git_status, :vim, :gtk4) == "SPC g g"
      assert ShortcutDisplay.format(nil, :find_file, :vim, :macos) == ""
    end
  end

  describe "cua editing model" do
    test "emits macOS ⌘ chords on :macos" do
      trie = Defaults.leader_trie()

      assert ShortcutDisplay.format(trie, :find_file, :cua, :macos) == "⌘P"
      assert ShortcutDisplay.format(trie, :project_find_file, :cua, :macos) == "⌘P"
      assert ShortcutDisplay.format(trie, :command_palette, :cua, :macos) == "⇧⌘P"
      assert ShortcutDisplay.format(trie, :new_buffer, :cua, :macos) == "⌘N"
      assert ShortcutDisplay.format(trie, :project_new, :cua, :macos) == "⇧⌘N"
      assert ShortcutDisplay.format(trie, :open_file_dialog, :cua, :macos) == "⌘O"
      assert ShortcutDisplay.format(trie, :toggle_file_tree, :cua, :macos) == "⌘B"
      assert ShortcutDisplay.format(trie, :task_review, :cua, :macos) == "⇧⌘R"
      assert ShortcutDisplay.format(trie, :keep_minga_change, :cua, :macos) == "⌘↩"
      assert ShortcutDisplay.format(trie, :reject_minga_change, :cua, :macos) == "⌘⌫"
    end

    test "never emits ⌘ on non-macOS platforms and leaves :open_file_dialog blank" do
      trie = Defaults.leader_trie()

      for platform <- @non_macos_platforms do
        assert ShortcutDisplay.format(trie, :find_file, :cua, platform) == "⌃P"
        assert ShortcutDisplay.format(trie, :project_find_file, :cua, platform) == "⌃P"
        assert ShortcutDisplay.format(trie, :command_palette, :cua, platform) == "⌃⇧P"
        assert ShortcutDisplay.format(trie, :new_buffer, :cua, platform) == "⌃N"
        assert ShortcutDisplay.format(trie, :project_new, :cua, platform) == "⌃⇧N"
        assert ShortcutDisplay.format(trie, :open_file_dialog, :cua, platform) == ""
        assert ShortcutDisplay.format(trie, :toggle_file_tree, :cua, platform) == "⌃B"
        assert ShortcutDisplay.format(trie, :task_review, :cua, platform) == "⌃⇧R"
        assert ShortcutDisplay.format(trie, :keep_minga_change, :cua, platform) == "⌃↩"
        assert ShortcutDisplay.format(trie, :reject_minga_change, :cua, platform) == "⌃⌫"

        for {command, _pair} <- ShortcutDisplay.cua_desktop_shortcuts() do
          refute ShortcutDisplay.format(trie, command, :cua, platform) =~ "⌘"
        end
      end
    end

    test "returns empty string for CUA-unbound actions" do
      trie =
        Defaults.leader_trie()
        |> Bindings.bind([{?g, 0}, {?g, 0}], :git_status, "Git status")

      for platform <- [:macos | @non_macos_platforms],
          command <- [:project_switch, :agent_session_history, :git_status, :project_add] do
        assert ShortcutDisplay.format(trie, command, :cua, platform) == ""
      end
    end

    test "every non-empty desktop ⌃ chord is bound across all four desktop CUA scopes" do
      trie = Defaults.leader_trie()

      for {command, _pair} <- ShortcutDisplay.cua_desktop_shortcuts() do
        hint = ShortcutDisplay.format(trie, command, :cua, :gtk4)

        if hint != "" do
          key = parse_ctrl_hint!(hint)
          expected_command = if command == :find_file, do: :project_find_file, else: command

          for scope <- @desktop_scopes do
            assert Scope.resolve_key(scope, :cua, key) == {:command, expected_command},
                   "expected #{hint} (#{inspect(key)}) in #{scope} :cua to run #{inspect(expected_command)}"
          end
        end
      end
    end

    test "in-file review ⌃ chords are bound in :editor :cua" do
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :gtk4) == "⌃↩"
      assert ShortcutDisplay.format(nil, :reject_minga_change, :cua, :gtk4) == "⌃⌫"
      assert Scope.resolve_key(:editor, :cua, {13, 0x02}) == {:command, :keep_minga_change}
      assert Scope.resolve_key(:editor, :cua, {127, 0x02}) == {:command, :reject_minga_change}
    end
  end

  @spec parse_ctrl_hint!(String.t()) :: Bindings.key()
  defp parse_ctrl_hint!("⌃⇧" <> <<letter::utf8>>) do
    {String.downcase(<<letter::utf8>>) |> :binary.first(), 0x03}
  end

  defp parse_ctrl_hint!("⌃" <> <<letter::utf8>>) do
    {String.downcase(<<letter::utf8>>) |> :binary.first(), 0x02}
  end
end
