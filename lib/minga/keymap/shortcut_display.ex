defmodule Minga.Keymap.ShortcutDisplay do
  @moduledoc """
  Pure Layer 0 shortcut formatter for shared chrome surfaces such as Home and Onboarding.

  Given the live leader trie, a command atom, the active editing model (`:vim` or `:cua`), and the frontend platform (`:macos`, `:gtk4`, `:tui`, `:web`, or `:headless`), `format/4` returns the single key hint string to display, or `""` when the command has no reachable shortcut in that context.

  In `:vim`, `format/4` reads the live `leader_trie` so user-remapped leader keys are reflected accurately (shortest sequence first, matching `Minga.Keymap.Scope.Agent.new_session_key_hint/3`). In `:cua`, it returns macOS `⌘` chords on `:macos`, Linux/terminal `⌃` chords on non-macOS platforms (never emitting `⌘` outside `:macos`), and `""` for commands with no CUA binding.
  """

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults

  @type editing_model :: :vim | :cua
  @type platform :: :macos | :gtk4 | :tui | :web | :headless
  @type command :: atom()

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
  """
  @spec format(Bindings.node_t() | nil, command(), editing_model(), platform()) :: String.t()
  def format(leader_trie, command, editing_model, platform)
      when is_atom(command) and editing_model in [:vim, :cua] and
             platform in [:macos, :gtk4, :tui, :web, :headless] do
    case editing_model do
      :vim -> format_vim(leader_trie, command)
      :cua -> format_cua(command, platform)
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

  @spec format_cua(command(), platform()) :: String.t()
  defp format_cua(command, platform) do
    case Map.get(@cua_shortcuts, command) do
      {macos_key, _linux_key} when platform == :macos -> macos_key
      {_macos_key, linux_key} -> linux_key
      nil -> ""
    end
  end
end
