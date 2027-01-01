defmodule Minga.Keymap.Scope.Editor do
  @moduledoc """
  Keymap scope for normal text editing.

  For vim modes (:normal, :insert, etc.), this scope provides no
  bindings because the Mode FSM handles all editor keybindings.

  For CUA mode, this scope provides Ctrl fallback bindings (undo,
  redo, paste, select-all, command palette) that terminals need
  because Cmd+key is intercepted by the terminal emulator. These
  bindings are resolved before `CUA.Dispatch` in the handler stack,
  which would otherwise silently eat Ctrl keys.

  The input router falls through to `Mode.process/3` (vim) or
  `CUA.Dispatch` (CUA) when this scope returns `:not_found`.
  """

  use Minga.Keymap.Scope.Builder,
    name: :editor,
    display_name: "Editor"

  alias Minga.Keymap.Bindings

  # Groups included by this scope.
  @cua_groups [:cua_cmd_chords, :cua_desktop_chords]

  @impl true
  @spec included_groups() :: [atom() | {atom(), keyword()}]
  def included_groups, do: @cua_groups

  # ── Keymap ─────────────────────────────────────────────────────────────────

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) ::
          Bindings.node_t()
  def keymap(:cua, _context),
    do: cua_trie() |> bind_stop() |> bind_cua_stop() |> bind_review_chords()

  def keymap(:normal, _context), do: Bindings.new() |> bind_stop() |> bind_review_chords()
  def keymap(_vim_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  # ⌘. is the macOS platform alias of SPC a s (docs/design/keys.md, rule 5): which-key and the menu bar show it on
  # Stop, so it works from a file as it does in the agent view.
  @spec bind_stop(Bindings.node_t()) :: Bindings.node_t()
  defp bind_stop(trie), do: Bindings.bind(trie, [{?., 0x08}], :agent_abort, "Stop")

  # ⌥. (Alt+.) is the non-Super CUA stop chord for Linux and terminals, matching ⌘. on macOS CUA.
  @spec bind_cua_stop(Bindings.node_t()) :: Bindings.node_t()
  defp bind_cua_stop(trie), do: Bindings.bind(trie, [{?., 0x04}], :agent_abort, "Stop")

  # In-file Minga change review chords (docs/design/keys.md, rules 4 and 5): ⌘↩ and ⌘⌫ keep or reject the pending change from a code buffer on macOS, with ⌃↩ and ⌃⌫ as terminal and Linux twins.
  @spec bind_review_chords(Bindings.node_t()) :: Bindings.node_t()
  defp bind_review_chords(trie) do
    trie
    |> Bindings.bind([{13, 0x08}], :keep_minga_change, "Keep Minga change")
    |> Bindings.bind([{127, 0x08}], :reject_minga_change, "Reject Minga change")
    |> Bindings.bind([{13, 0x02}], :keep_minga_change, "Keep Minga change")
    |> Bindings.bind([{127, 0x02}], :reject_minga_change, "Reject Minga change")
  end

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus), do: []

  # ── CUA bindings ───────────────────────────────────────────────────────

  @spec cua_trie() :: Bindings.node_t()
  defp cua_trie do
    build_trie(
      groups: @cua_groups,
      then: fn trie ->
        Bindings.bind(trie, [{?., 0x02}], :act_menu, "Act on the current target")
      end
    )
  end
end
