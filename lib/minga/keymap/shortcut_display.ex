defmodule Minga.Keymap.ShortcutDisplay do
  @moduledoc """
  Pure Layer 0 shortcut formatter for shared chrome surfaces such as Home and Onboarding.

  Given the live leader trie, a command atom, the active editing model (`:vim` or `:cua`), and the frontend platform (`:macos`, `:gtk4`, `:tui`, `:web`, or `:headless`), `format/4` returns the single key hint string to display, or `""` when the command has no reachable shortcut in that context.

  In `:vim`, `format/4` reads the live `leader_trie` so user-remapped leader keys are reflected accurately (shortest sequence first, matching `Minga.Keymap.Scope.Agent.new_session_key_hint/3`). In `:cua`, it returns macOS `⌘` chords on `:macos`, Linux/terminal `⌃` chords on non-macOS platforms (never emitting `⌘` outside `:macos`), and `""` for commands with no CUA binding.
  """

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Keymap.PromptKeys

  import Bitwise, only: [band: 2, |||: 2]

  @shift 0x01
  @ctrl 0x02
  @alt 0x04
  @super 0x08

  @backspace 127
  @escape 27

  @named_cua_codepoints [13, 9, @backspace, @escape]
  # Kitty named key ranges emitted by KeyPressIdentity.swift and rust/minga-gtk/src/shell/keys.rs
  # (arrows 57_350..57_353, Home/End/PgUp/PgDn/F1-F12/Delete 57_360..57_376).
  defguardp is_named_cua_key(cp)
            when cp in @named_cua_codepoints or cp in 57_350..57_353 or cp in 57_360..57_376

  # MingaEditor.Input.Interrupt consumes {?g, @ctrl} and {7, 0} in overlay_handlers before scoped dispatch.
  defguardp is_interrupt_key(key) when key == {?g, @ctrl} or key == {7, 0}

  # MingaEditor.Input.GlobalBindings intercepts Ctrl+S, Cmd+S, and Ctrl+Q after WhichKey yields in Vim.
  defguardp is_global_save_or_quit(cp, mods)
            when (cp == ?s and (band(mods, @ctrl) != 0 or mods == @super)) or
                   (cp == ?q and band(mods, @ctrl) != 0)

  # Cmd+key chords intercepted by macOS menus (EditorFocusPolicy.shouldYieldSystemCommandShortcut)
  # or by EditorNSView+Keyboard.swift (Cmd+V paste, Cmd+G Find Pasteboard) before key dispatch.
  # Uppercase N/P/R/S/Z reflect [.command, .shift] menu shortcuts after Shift stripping.
  @macos_intercepted_cmd_chars ~c"qhmnopswzxcvafb,=+-0[]gNPRSZ"
  # Cmd+V and Cmd+G are intercepted whenever .command is held, regardless of other modifiers.
  @macos_any_mod_cmd_chars ~c"vg"

  @type editing_model :: :vim | :cua
  @type platform :: :macos | :gtk4 | :tui | :web | :headless
  @type command :: atom()
  @type format_opt ::
          {:cua_trie, Bindings.node_t() | nil}
          | {:cua_overrides, Bindings.node_t() | nil}

  # Desktop CUA chords guaranteed across all four desktop scopes (`:editor`, `:agent`,
  # `:file_tree`, `:git_status`) via `:cua_desktop_chords`, paired with their macOS menu
  # items in `MingaMenuCommands`. `:find_file` maps to `:project_find_file`, which falls
  # back to `:find_file` when neither a conversation root nor an active project exists.
  @cua_desktop_shortcuts %{
    project_find_file: {"⌘P", "⌃P"},
    find_file: {"⌘P", "⌃P"},
    command_palette: {"⇧⌘P", "⌃⇧P"},
    new_buffer: {"⌘N", "⌃N"},
    project_new: {"⇧⌘N", "⌃⇧N"},
    open_file_dialog: {"⌘O", ""},
    toggle_file_tree: {"⌘B", "⌃B"},
    task_review: {"⇧⌘R", "⌃⇧R"}
  }

  # In-file CUA chords bound only in `:editor` (ADR-0007).
  @cua_editor_shortcuts %{
    keep_minga_change: {"⌘↩", "⌃↩"},
    reject_minga_change: {"⌘⌫", "⌃⌫"}
  }

  @cua_shortcuts Map.merge(@cua_desktop_shortcuts, @cua_editor_shortcuts)

  @doc """
  Formats the display shortcut for `command` given the live `leader_trie`, `editing_model`, and `platform`.

  Returns `""` when `command` has no shortcut in that context, and never emits a `⌘` glyph on any platform other than `:macos`.

  Options:
  * `:cua_trie` - effective `{:editor, :cua}` trie used to resolve CUA shortcuts handled by the editor. When `platform == :macos`, native macOS menu shortcuts in `cua_desktop_shortcuts/0` are preserved.
  * `:cua_overrides` - user `{:editor, :cua}` override trie so explicit custom CUA bindings take precedence over built-in defaults when both remain bound.
  """
  @spec format(Bindings.node_t() | nil, command(), editing_model(), platform(), [format_opt()]) ::
          String.t()
  def format(leader_trie, command, editing_model, platform, opts \\ [])
      when is_atom(command) and editing_model in [:vim, :cua] and
             platform in [:macos, :gtk4, :tui, :web, :headless] and is_list(opts) do
    case editing_model do
      :vim -> format_vim(leader_trie, command, platform)
      :cua -> format_cua(command, platform, opts)
    end
  end

  @doc """
  Returns the map of CUA desktop shortcuts guaranteed across all four desktop scopes (`:editor`, `:agent`, `:file_tree`, `:git_status`).
  """
  @spec cua_desktop_shortcuts() :: %{command() => {String.t(), String.t()}}
  def cua_desktop_shortcuts, do: @cua_desktop_shortcuts

  @spec format_vim(Bindings.node_t() | nil, command(), platform()) :: String.t()
  defp format_vim(nil, _command, _platform), do: ""

  defp format_vim(%Bindings.Node{} = leader_trie, command, platform) do
    leader_trie
    |> Bindings.sequences_for_command(command)
    |> Enum.find(&reachable_vim_sequence?(leader_trie, &1, command, platform))
    |> case do
      nil -> ""
      keys -> Enum.map_join([Defaults.leader_key() | keys], " ", &format_vim_key/1)
    end
  end

  # `Bindings.format_key/1` omits `@shift` (`0x01`) for existing WhichKey / Help contracts; preserve
  # it here so shifted leader bindings like `SPC C-S-k` do not collapse into `SPC C-k`.
  @spec format_vim_key(Bindings.key()) :: String.t()
  defp format_vim_key({cp, mods}) when band(mods, @shift) != 0 do
    vim_modifier_prefix(mods) <> vim_key_base(cp)
  end

  defp format_vim_key(key), do: Bindings.format_key(key)

  @spec vim_modifier_prefix(non_neg_integer()) :: String.t()
  defp vim_modifier_prefix(modifiers) do
    for {bit, prefix} <- [{@ctrl, "C-"}, {@alt, "M-"}, {@super, "D-"}, {@shift, "S-"}],
        band(modifiers, bit) != 0,
        into: "",
        do: prefix
  end

  @spec vim_key_base(non_neg_integer()) :: String.t()
  defp vim_key_base(9), do: "TAB"
  defp vim_key_base(13), do: "RET"
  defp vim_key_base(27), do: "ESC"
  defp vim_key_base(127), do: "DEL"
  defp vim_key_base(32), do: "SPC"
  defp vim_key_base(cp) when cp in [57_352, 0xF700], do: "↑"
  defp vim_key_base(cp) when cp in [57_353, 0xF701], do: "↓"
  defp vim_key_base(cp) when cp in [57_350, 0xF702], do: "←"
  defp vim_key_base(cp) when cp in [57_351, 0xF703], do: "→"
  defp vim_key_base(57_362), do: "PgUp"
  defp vim_key_base(57_363), do: "PgDn"
  defp vim_key_base(cp), do: <<cp::utf8>>

  # Live dispatch fires the command on the first intermediate node that carries one (Bindings.lookup/2),
  # shadowing deeper sequences underneath it. Input.Interrupt consumes C-g before which-key/mode,
  # Input.WhichKey abandons on Escape, Mode.Normal consumes unmodified Backspace before leader lookup,
  # Input.GlobalBindings handles Ctrl+S / Cmd+S / Ctrl+Q in Vim, and the frontend must actually
  # emit each step key (e.g. GTK4 intercepts C-S-c / C-S-v and IM C-S-u / C-S-e before key_press).
  @spec reachable_vim_sequence?(Bindings.node_t(), [Bindings.key()], command(), platform()) ::
          boolean()
  defp reachable_vim_sequence?(node, [key], command, platform) do
    reachable_vim_key?(key, platform) and Bindings.lookup(node, key) == {:command, command}
  end

  defp reachable_vim_sequence?(node, [key | rest], command, platform) do
    if reachable_vim_key?(key, platform) do
      case Bindings.lookup(node, key) do
        {:prefix, child} -> reachable_vim_sequence?(child, rest, command, platform)
        _other -> false
      end
    else
      false
    end
  end

  defp reachable_vim_sequence?(_node, [], _command, _platform), do: false

  @spec reachable_vim_key?(Bindings.key(), platform()) :: boolean()
  defp reachable_vim_key?(key, _platform) when is_interrupt_key(key), do: false
  defp reachable_vim_key?({@backspace, 0}, _platform), do: false
  defp reachable_vim_key?({@escape, _mods}, _platform), do: false
  defp reachable_vim_key?({cp, mods}, _platform) when is_global_save_or_quit(cp, mods), do: false
  defp reachable_vim_key?(key, platform), do: frontend_dispatches_key?(key, platform)

  @spec format_cua(command(), platform(), [format_opt()]) :: String.t()
  defp format_cua(command, :macos, opts) when is_map_key(@cua_desktop_shortcuts, command) do
    cua_trie = Keyword.get(opts, :cua_trie)
    cua_overrides = Keyword.get(opts, :cua_overrides)

    case best_cua_key(cua_trie, cua_overrides, command, :macos, overrides_only: true) do
      nil -> format_static_cua(command, :macos)
      key -> PromptKeys.format_chord(key)
    end
  end

  defp format_cua(command, platform, opts) do
    case Keyword.get(opts, :cua_trie) do
      %Bindings.Node{} = cua_trie ->
        cua_overrides = Keyword.get(opts, :cua_overrides)

        case best_cua_key(cua_trie, cua_overrides, command, platform, overrides_only: false) do
          nil -> ""
          key -> PromptKeys.format_chord(key)
        end

      nil ->
        format_static_cua(command, platform)
    end
  end

  @spec format_static_cua(command(), platform()) :: String.t()
  defp format_static_cua(command, platform) do
    case Map.get(@cua_shortcuts, command) do
      {macos_key, _linux_key} when platform == :macos -> macos_key
      {_macos_key, linux_key} -> linux_key
      nil -> ""
    end
  end

  @spec best_cua_key(
          Bindings.node_t() | nil,
          Bindings.node_t() | nil,
          command(),
          platform(),
          keyword()
        ) :: Bindings.key() | nil
  defp best_cua_key(nil, nil, _command, _platform, _opts), do: nil

  defp best_cua_key(cua_trie, cua_overrides, command, platform, opts) do
    trie = cua_trie || cua_overrides
    overrides_only? = Keyword.fetch!(opts, :overrides_only)

    trie
    |> Bindings.commands()
    |> Enum.flat_map(fn
      # Input.Scoped.resolve_editor_key/3 only dispatches single-key bindings in {:editor, :cua};
      # multi-key sequences return {:prefix, _} without storing a pending prefix.
      {[key], ^command} ->
        if reachable_cua_key?(key, platform) and
             (not overrides_only? or override_matches?(cua_overrides, key, command)),
           do: [key],
           else: []

      _other ->
        []
    end)
    |> Enum.min_by(&cua_key_rank(&1, cua_overrides, command), fn -> nil end)
  end

  @spec reachable_cua_key?(Bindings.key(), platform()) :: boolean()
  defp reachable_cua_key?(key, _platform) when is_interrupt_key(key), do: false
  defp reachable_cua_key?(key, platform), do: frontend_dispatches_key?(key, platform)

  # Matches what each frontend actually sends to the BEAM:
  # - GTK4 (`rust/minga-gtk/src/shell/keys.rs`, `app.rs`) lowercases modified Unicode letters,
  #   gives the input method first refusal on ⌃⇧U / ⌃⇧E, intercepts ⌃⇧C / ⌃⇧V for clipboard
  #   Copy / Paste before the keymap, and never dispatches ⌘ chords.
  # - macOS (`EditorNSView+Keyboard.swift`, `KeyPressIdentity.swift`, `EditorFocusPolicy.swift`)
  #   routes Option+printable through AppKit IME, lowercases shifted Control letters, strips Shift
  #   on Command+printable chords, and yields system/menu Command chords before dispatch.
  @spec frontend_dispatches_key?(Bindings.key(), platform()) :: boolean()
  defp frontend_dispatches_key?({cp, mods}, :macos) when is_named_cua_key(cp) do
    is_integer(mods)
  end

  defp frontend_dispatches_key?({cp, 0}, :macos), do: cp >= 32

  defp frontend_dispatches_key?({cp, mods}, :macos) do
    cond do
      band(mods, @super) != 0 and cp in @macos_any_mod_cmd_chars ->
        false

      band(mods, @ctrl) != 0 ->
        lowercase_codepoint?(cp) and not (mods == (@ctrl ||| @super) and cp == ?f)

      band(mods, @super) != 0 ->
        band(mods, @shift ||| @alt) == 0 and
          not (mods == @super and cp in @macos_intercepted_cmd_chars)

      true ->
        false
    end
  end

  defp frontend_dispatches_key?({cp, mods}, _non_macos) when is_named_cua_key(cp) do
    band(mods, @super) == 0
  end

  defp frontend_dispatches_key?({cp, 0}, _non_macos), do: cp >= 32

  defp frontend_dispatches_key?({cp, mods}, _non_macos) do
    band(mods, @super) == 0 and
      band(mods, @ctrl ||| @alt) != 0 and
      lowercase_codepoint?(cp) and
      not (mods == (@ctrl ||| @shift) and cp in [?c, ?v, ?u, ?e])
  end

  @spec lowercase_codepoint?(non_neg_integer()) :: boolean()
  defp lowercase_codepoint?(cp) do
    char = <<cp::utf8>>
    String.downcase(char) == char
  end

  @spec cua_key_rank(Bindings.key(), Bindings.node_t() | nil, command()) ::
          {0 | 1, 0 | 1 | 2, Bindings.key()}
  defp cua_key_rank(key, cua_overrides, command) do
    override_rank = if override_matches?(cua_overrides, key, command), do: 0, else: 1
    {override_rank, modifier_rank(key), key}
  end

  @spec override_matches?(Bindings.node_t() | nil, Bindings.key(), command()) :: boolean()
  defp override_matches?(%Bindings.Node{} = cua_overrides, key, command) do
    Bindings.lookup(cua_overrides, key) == {:command, command}
  end

  defp override_matches?(nil, _key, _command), do: false

  @spec modifier_rank(Bindings.key()) :: 0 | 1 | 2
  defp modifier_rank({_cp, mods}) do
    cond do
      band(mods, @super) != 0 -> 0
      band(mods, @ctrl) != 0 -> 1
      true -> 2
    end
  end
end
