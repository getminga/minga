defmodule Minga.Keymap.ShortcutDisplay do
  @moduledoc """
  Pure Layer 0 shortcut formatter for shared chrome surfaces such as Home and Onboarding.

  Given the live leader trie, a command atom, the active editing model (`:vim` or `:cua`), and the frontend platform (`:macos`, `:gtk4`, `:tui`, `:web`, or `:headless`), `format/4` returns the single key hint string to display, or `""` when the command has no reachable shortcut in that context.

  In `:vim`, `format/4` reads the live `leader_trie` so user-remapped leader keys are reflected accurately (shortest sequence first, matching `Minga.Keymap.Scope.Agent.new_session_key_hint/3`). In `:cua`, it returns macOS `⌘` chords on `:macos`, Linux/terminal `⌃` chords on non-macOS platforms (never emitting `⌘` outside `:macos`), and `""` for commands with no CUA binding.
  """

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Keymap.PromptKeys

  import Bitwise, only: [band: 2]

  @shift 0x01
  @ctrl 0x02
  @super 0x08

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
      :vim -> format_vim(leader_trie, command)
      :cua -> format_cua(command, platform, opts)
    end
  end

  @doc """
  Returns the map of CUA desktop shortcuts guaranteed across all four desktop scopes (`:editor`, `:agent`, `:file_tree`, `:git_status`).
  """
  @spec cua_desktop_shortcuts() :: %{command() => {String.t(), String.t()}}
  def cua_desktop_shortcuts, do: @cua_desktop_shortcuts

  @spec format_vim(Bindings.node_t() | nil, command()) :: String.t()
  defp format_vim(nil, _command), do: ""

  defp format_vim(%Bindings.Node{} = leader_trie, command) do
    case Bindings.sequences_for_command(leader_trie, command) do
      [keys | _longer] -> Bindings.format_sequence([Defaults.leader_key() | keys])
      [] -> ""
    end
  end

  @spec format_cua(command(), platform(), [format_opt()]) :: String.t()
  defp format_cua(command, :macos, _opts) when is_map_key(@cua_desktop_shortcuts, command) do
    {macos_key, _linux_key} = Map.fetch!(@cua_desktop_shortcuts, command)
    macos_key
  end

  defp format_cua(command, platform, opts) do
    case Keyword.get(opts, :cua_trie) do
      %Bindings.Node{} = cua_trie ->
        cua_overrides = Keyword.get(opts, :cua_overrides)
        format_cua_from_trie(cua_trie, cua_overrides, command, platform)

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

  @spec format_cua_from_trie(Bindings.node_t(), Bindings.node_t() | nil, command(), platform()) ::
          String.t()
  defp format_cua_from_trie(cua_trie, cua_overrides, command, platform) do
    cua_trie
    |> Bindings.commands()
    |> Enum.filter(fn {keys, bound_command} ->
      bound_command == command and reachable_cua_sequence?(keys, cua_trie, command, platform)
    end)
    |> Enum.min_by(fn {keys, _cmd} -> cua_sequence_rank(keys, cua_overrides, command) end, fn ->
      nil
    end)
    |> case do
      {keys, _cmd} -> Enum.map_join(keys, " ", &PromptKeys.format_chord/1)
      nil -> ""
    end
  end

  @spec reachable_cua_sequence?([Bindings.key()], Bindings.node_t(), command(), platform()) ::
          boolean()
  defp reachable_cua_sequence?(keys, cua_trie, command, platform) do
    Enum.all?(keys, fn key ->
      reachable_cua_key?(key, platform) and
        not displaced_uppercase_twin?(key, cua_trie, command)
    end)
  end

  @spec reachable_cua_key?(Bindings.key(), platform()) :: boolean()
  defp reachable_cua_key?({_cp, mods}, platform) when platform != :macos,
    do: band(mods, @super) == 0

  defp reachable_cua_key?(_key, :macos), do: true

  # SharedGroups.cua_desktop_chords binds both lowercase (C-S-n) and uppercase ({?N, ctrl | shift})
  # forms of shifted desktop chords. GTK4 and KeyParser send the lowercase form, so if the user
  # rebinds C-S-n to another command, the uppercase twin in Scope.Editor must not keep claiming
  # the shortcut for the displaced default command.
  @spec displaced_uppercase_twin?(Bindings.key(), Bindings.node_t(), command()) :: boolean()
  defp displaced_uppercase_twin?({cp, mods}, cua_trie, command) when cp in ?A..?Z do
    if band(mods, @shift) != 0 do
      case Bindings.lookup(cua_trie, {cp + 32, mods}) do
        {:command, other} when other != command -> true
        {:prefix, _node} -> true
        _other -> false
      end
    else
      false
    end
  end

  defp displaced_uppercase_twin?(_key, _cua_trie, _command), do: false

  @spec cua_sequence_rank([Bindings.key()], Bindings.node_t() | nil, command()) ::
          {pos_integer(), 0 | 1, 0 | 1 | 2, [Bindings.key()]}
  defp cua_sequence_rank(keys, cua_overrides, command) do
    override_rank = if override_matches?(cua_overrides, keys, command), do: 0, else: 1
    key_rank = cua_key_rank(keys)
    {length(keys), override_rank, key_rank, keys}
  end

  @spec override_matches?(Bindings.node_t() | nil, [Bindings.key()], command()) :: boolean()
  defp override_matches?(%Bindings.Node{} = cua_overrides, keys, command) do
    case Bindings.lookup_sequence(cua_overrides, keys) do
      {:command, ^command, _desc} -> true
      _other -> false
    end
  end

  defp override_matches?(nil, _keys, _command), do: false

  @spec cua_key_rank([Bindings.key()]) :: 0 | 1 | 2
  defp cua_key_rank([{_cp, mods}]) do
    cond do
      band(mods, @super) != 0 -> 0
      band(mods, @ctrl) != 0 -> 1
      true -> 2
    end
  end

  defp cua_key_rank(_keys), do: 2
end
