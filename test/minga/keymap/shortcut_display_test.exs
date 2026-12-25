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

    test "skips Vim sequences shadowed by a command on an intermediate prefix key" do
      shadowed =
        Defaults.leader_trie()
        |> Bindings.bind([{?p, 0}], :new_buffer, "New buffer")

      assert ShortcutDisplay.format(shadowed, :project_new, :vim, :macos) == ""
      assert ShortcutDisplay.format(shadowed, :project_new, :vim, :gtk4) == ""

      with_fallback =
        shadowed
        |> Bindings.bind([{?n, 0}, {?p, 0}], :project_new, "New project")

      assert ShortcutDisplay.format(with_fallback, :project_new, :vim, :macos) == "SPC n p"
    end

    test "preserves Shift modifier in Vim shifted leader shortcuts like SPC C-S-k" do
      {:ok, keys} = Minga.Keymap.KeyParser.parse("C-S-k")

      remapped =
        Defaults.leader_trie()
        |> Bindings.unbind([{?p, 0}, {?n, 0}])
        |> Bindings.bind(keys, :project_new, "New project")

      assert ShortcutDisplay.format(remapped, :project_new, :vim, :macos) == "SPC C-S-k"
      assert ShortcutDisplay.format(remapped, :project_new, :vim, :gtk4) == "SPC C-S-k"
    end

    test "skips Vim leader sequences with GTK clipboard chords (C-S-c, C-S-v) or unmodified Backspace" do
      {:ok, copy_keys} = Minga.Keymap.KeyParser.parse("C-S-c")
      {:ok, paste_keys} = Minga.Keymap.KeyParser.parse("C-S-v")

      clipboard_trie =
        Defaults.leader_trie()
        |> Bindings.unbind([{?p, 0}, {?n, 0}])
        |> Bindings.bind(copy_keys, :project_new, "New project")
        |> Bindings.unbind([{?a, 0}, {?r, 0}])
        |> Bindings.bind(paste_keys, :task_review, "Review")

      # GTK4 intercepts C-S-c and C-S-v as clipboard Copy/Paste even after SPC
      assert ShortcutDisplay.format(clipboard_trie, :project_new, :vim, :gtk4) == ""
      assert ShortcutDisplay.format(clipboard_trie, :task_review, :vim, :gtk4) == ""
      # macOS does not intercept C-S-c / C-S-v, so they stay reachable there
      assert ShortcutDisplay.format(clipboard_trie, :project_new, :vim, :macos) == "SPC C-S-c"
      assert ShortcutDisplay.format(clipboard_trie, :task_review, :vim, :macos) == "SPC C-S-v"

      # Mode.Normal consumes unmodified Backspace ({127, 0}) before leader trie lookup
      backspace_trie =
        Defaults.leader_trie()
        |> Bindings.unbind([{?p, 0}, {?n, 0}])
        |> Bindings.bind([{127, 0}], :project_new, "New project")
        |> Bindings.bind([{?n, 0}, {127, 0}], :task_review, "Review")

      for platform <- [:macos, :gtk4] do
        assert ShortcutDisplay.format(backspace_trie, :project_new, :vim, platform) == ""
        assert ShortcutDisplay.format(backspace_trie, :task_review, :vim, platform) == "SPC a r"
      end

      # With SPC a r unbound and only SPC n DEL bound, :task_review stays blank
      only_del_review = Bindings.unbind(backspace_trie, [{?a, 0}, {?r, 0}])
      assert ShortcutDisplay.format(only_del_review, :task_review, :vim, :macos) == ""
    end

    test "skips Vim leader sequences intercepted by GlobalBindings (C-s, C-q) or WhichKey Escape" do
      intercepted_trie =
        Defaults.leader_trie()
        |> Bindings.unbind([{?p, 0}, {?n, 0}])
        |> Bindings.bind([{?s, 0x02}], :project_new, "New project")
        |> Bindings.bind([{?q, 0x02}], :project_new, "New project")
        |> Bindings.bind([{27, 0}], :project_new, "New project")
        |> Bindings.bind([{?n, 0}, {27, 0}], :project_new, "New project")

      for platform <- [:macos, :gtk4] do
        assert ShortcutDisplay.format(intercepted_trie, :project_new, :vim, platform) == ""
      end

      # Adding a non-intercepted fallback reveals it cleanly while keeping intercepted chords hidden
      with_fallback =
        Bindings.bind(intercepted_trie, [{?n, 0}, {?p, 0}], :project_new, "New project")

      assert ShortcutDisplay.format(with_fallback, :project_new, :vim, :macos) == "SPC n p"
      assert ShortcutDisplay.format(with_fallback, :project_new, :vim, :gtk4) == "SPC n p"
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

    test "resolves effective :editor :cua bindings with displaced defaults and live replacements while preserving native macOS menu shortcuts" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-k", :keep_minga_change, "Keep")

      cua_trie = Scope.keymap_node(:editor, :cua, keymap_server: keymap)
      cua_overrides = Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      opts = [cua_trie: cua_trie, cua_overrides: cua_overrides]

      # GTK4 reflects the displaced default (`C-S-n` -> :new_buffer leaves :project_new blank)
      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, opts) == ""
      assert ShortcutDisplay.format(nil, :command_palette, :cua, :gtk4, opts) == "⌃⇧P"
      # Live Control replacement in {:editor, :cua} takes precedence on both platforms
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :gtk4, opts) == "⌃K"
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos, opts) == "⌃K"

      # Native macOS menu shortcut remains as fallback on :macos when no override exists for :project_new
      assert ShortcutDisplay.format(nil, :project_new, :cua, :macos, opts) == "⇧⌘N"

      # Adding a reachable live override for :project_new takes precedence over the macOS menu fallback
      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-k", :project_new, "New project")

      updated_opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, updated_opts) == "⌃⇧K"
      assert ShortcutDisplay.format(nil, :project_new, :cua, :macos, updated_opts) == "⌃⇧K"
    end

    test "ignores GTK clipboard/IM chords (C-S-c, C-S-v, C-S-u, C-S-e) and uppercase modified letters (C-K, C-É) on non-macOS" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-c", :project_new, "New project")

      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-K", :project_new, "New project")
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-É", :project_new, "New project")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-u", :project_new, "New project")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-e", :project_new, "New project")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-v", :task_review, "Review edits")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      # Neither C-S-c, C-K, C-É, C-S-u, nor C-S-e can dispatch :project_new on GTK4, so it stays blank
      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, opts) == ""
      # C-S-v is intercepted by GTK4 Paste, so :task_review keeps its reachable default ⌃⇧R
      assert ShortcutDisplay.format(nil, :task_review, :cua, :gtk4, opts) == "⌃⇧R"

      # Lowercase C-é IS dispatched by GTK4 (keys.rs sends lowercase Unicode base)
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-é", :project_new, "New project")

      updated_opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, updated_opts) == "⌃É"
    end

    test "preserves single-key C-ß as ⌃ß when uppercasing expands to two letters on :gtk4 and :macos" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-ß", :project_new, "New project")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, opts) == "⌃ß"
      assert ShortcutDisplay.format(nil, :project_new, :cua, :macos, opts) == "⌃ß"
    end

    test "ignores macOS Option+printable chords (M-k) and preserves reachable fallbacks or blank when displaced" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "M-k", :keep_minga_change, "Keep")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      # On :macos, Option+printable routes through IME so M-k is ignored and ⌘↩ stays visible
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos, opts) == "⌘↩"
      # On :gtk4, Alt+k bypasses IME so ⌥K is reachable
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :gtk4, opts) == "⌥K"

      # When both ⌘↩ and ⌃↩ are displaced on :macos and only M-k remains, :keep_minga_change is blank
      displaced_trie =
        Scope.Editor.keymap(:cua, [])
        |> Bindings.bind([{13, 0x08}], :newline, "Newline")
        |> Bindings.bind([{13, 0x02}], :newline, "Newline")
        |> Bindings.bind([{?k, 0x04}], :keep_minga_change, "Keep")

      displaced_overrides =
        Bindings.bind(Bindings.new(), [{?k, 0x04}], :keep_minga_change, "Keep")

      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos,
               cua_trie: displaced_trie,
               cua_overrides: displaced_overrides
             ) == ""
    end

    test "ignores macOS intercepted Cmd+Ctrl+v/g, Cmd+Option+printable, and uppercase yielded Cmd+N/P/R/S/Z chords" do
      unreachable_chords = [
        # Cmd+Ctrl+v and Cmd+Ctrl+g (EditorNSView+Keyboard.swift intercepts .command + v/g)
        {?v, 0x0A},
        {?g, 0x0A},
        # Cmd+Option+v, Cmd+Option+g, and Cmd+Option+k (AppKit IME produces dead-key chars)
        {?v, 0x0C},
        {?g, 0x0C},
        {?k, 0x0C},
        # Uppercase yielded [.command, .shift] menu chords after Shift stripping
        {?N, 0x08},
        {?P, 0x08},
        {?R, 0x08},
        {?S, 0x08},
        {?Z, 0x08},
        # Uppercase Unicode Control chords lowercased by KeyPressIdentity.controlCharacters(from:)
        {?É, 0x03},
        {?É, 0x02}
      ]

      base_displaced =
        Scope.Editor.keymap(:cua, [])
        |> Bindings.bind([{13, 0x08}], :newline, "Newline")
        |> Bindings.bind([{13, 0x02}], :newline, "Newline")

      for key <- unreachable_chords do
        trie = Bindings.bind(base_displaced, [key], :keep_minga_change, "Keep")
        overrides = Bindings.bind(Bindings.new(), [key], :keep_minga_change, "Keep")

        assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos,
                 cua_trie: trie,
                 cua_overrides: overrides
               ) == "",
               "expected #{inspect(key)} to be unreachable on :macos"
      end

      # With ⌘↩ still present, unreachable Cmd chords leave ⌘↩ visible
      reachable_fallback_trie =
        Enum.reduce(unreachable_chords, Scope.Editor.keymap(:cua, []), fn key, acc ->
          Bindings.bind(acc, [key], :keep_minga_change, "Keep")
        end)

      reachable_fallback_overrides =
        Enum.reduce(unreachable_chords, Bindings.new(), fn key, acc ->
          Bindings.bind(acc, [key], :keep_minga_change, "Keep")
        end)

      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos,
               cua_trie: reachable_fallback_trie,
               cua_overrides: reachable_fallback_overrides
             ) == "⌘↩"
    end

    test "ignores global C-g interrupt chord in {:editor, :cua} on both platforms" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-g", :keep_minga_change, "Keep")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      # C-g is consumed by Input.Interrupt before scoped dispatch, so reachable defaults remain
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos, opts) == "⌘↩"
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :gtk4, opts) == "⌃↩"

      displaced_trie =
        Scope.Editor.keymap(:cua, [])
        |> Bindings.bind([{13, 0x08}], :newline, "Newline")
        |> Bindings.bind([{13, 0x02}], :newline, "Newline")
        |> Bindings.bind([{?g, 0x02}], :keep_minga_change, "Keep")

      displaced_overrides =
        Bindings.bind(Bindings.new(), [{?g, 0x02}], :keep_minga_change, "Keep")

      for platform <- [:macos, :gtk4] do
        assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, platform,
                 cua_trie: displaced_trie,
                 cua_overrides: displaced_overrides
               ) == ""
      end
    end

    test "accepts unmodified printable keys like x in {:editor, :cua} when the default is displaced" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "x", :project_new, "New project")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, opts) == "x"
      assert ShortcutDisplay.format(nil, :project_new, :cua, :macos, opts) == "x"

      # Unmodified printable keys work for editor-handled review chords on both platforms too
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "k", :keep_minga_change, "Keep")

      updated_opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :gtk4, updated_opts) == "k"
      assert ShortcutDisplay.format(nil, :keep_minga_change, :cua, :macos, updated_opts) == "k"
    end

    test "ignores unreachable multi-key bindings in {:editor, :cua} when the default is displaced" do
      keymap = start_supervised!({Minga.Keymap.Active, name: nil})
      :ok = Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-n", :new_buffer, "New buffer")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-x p", :project_new, "New project")

      :ok =
        Minga.Keymap.Active.bind(keymap, {:editor, :cua}, "C-S-r p", :task_review, "Review edits")

      opts = [
        cua_trie: Scope.keymap_node(:editor, :cua, keymap_server: keymap),
        cua_overrides: Minga.Keymap.Active.scope_trie(keymap, :editor, :cua)
      ]

      assert ShortcutDisplay.format(nil, :project_new, :cua, :gtk4, opts) == ""
      assert ShortcutDisplay.format(nil, :task_review, :cua, :gtk4, opts) == ""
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
