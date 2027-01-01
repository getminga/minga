defmodule Minga.Keymap.Scope.SessionsSidebar do
  @moduledoc """
  Flat modal keymap scope for the left Sessions sidebar.

  All keys resolve through `MingaEditor.Input.SessionsSidebar` while the sidebar holds keyboard focus. Bare `SPC` yields to the global leader in Vim Normal mode so `SPC a l` toggles cleanly.
  """

  use Minga.Keymap.Scope.Builder,
    name: :sessions_sidebar,
    display_name: "Sessions",
    modal: true

  alias Minga.Keymap.Bindings

  import Minga.Keymap.Sigil

  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_up_mac 0xF700
  @arrow_down_mac 0xF701

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) ::
          Bindings.node_t()
  def keymap(state, _context) when state in [:normal, :cua], do: trie()
  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Sessions",
       [
         {"j / k", "Move"},
         {"o", "Peek session in Chat"},
         {"↩", "Open session and focus Chat"},
         {"v", "Open selected session side by side"},
         {"s", "Open selected session below"},
         {"[ / ]", "Previous / next scope (All, Active, Archived)"},
         {"F", "Toggle current project / All projects"},
         {"/", "Filter sessions"},
         {"Tab", "Expand / collapse subagents or project"},
         {"c", "New session"},
         {"r", "Rename session"},
         {"A", "Archive / restore session"},
         {"x", "Stop running session, after asking"},
         {"R", "Review changes"},
         {"y / a / t / l / = / n", "Answer approval when a Needs you row is selected"},
         {"⌃. / g.", "Open Actions menu"},
         {"q / esc", "Clear filter, then close"}
       ]}
    ]
  end

  @spec trie() :: Bindings.node_t()
  defp trie do
    Bindings.new()
    |> Bindings.bind(~k(j), :sessions_next, "Next session")
    |> Bindings.bind(~k(k), :sessions_prev, "Previous session")
    |> Bindings.bind([{@arrow_down, 0}], :sessions_next, "Next session")
    |> Bindings.bind([{@arrow_down_mac, 0}], :sessions_next, "Next session")
    |> Bindings.bind([{@arrow_up, 0}], :sessions_prev, "Previous session")
    |> Bindings.bind([{@arrow_up_mac, 0}], :sessions_prev, "Previous session")
    |> Bindings.bind(~k(o), :sessions_peek, "Peek session")
    |> Bindings.bind(~k(RET), :sessions_open, "Open session")
    |> Bindings.bind(~k(v), :sessions_open_split_vertical, "Open side by side")
    |> Bindings.bind(~k(s), :sessions_open_split_horizontal, "Open below")
    |> Bindings.bind(~k([), :sessions_prev_scope, "Previous scope")
    |> Bindings.bind(~k(]), :sessions_next_scope, "Next scope")
    |> Bindings.bind(~k(F), :sessions_toggle_projects, "Toggle all projects")
    |> Bindings.bind(~k(/), :sessions_filter, "Filter sessions")
    |> Bindings.bind(~k(TAB), :sessions_toggle_expand, "Toggle expand")
    |> Bindings.bind(~k(c), :sessions_new, "New session")
    |> Bindings.bind(~k(r), :sessions_rename, "Rename session")
    |> Bindings.bind(~k(A), :sessions_toggle_archive, "Archive or restore session")
    |> Bindings.bind(~k(x), :sessions_stop, "Stop running session")
    |> Bindings.bind(~k(R), :sessions_review, "Review changes")
    |> Bindings.bind(~k(y), :sessions_approve, "Allow once")
    |> Bindings.bind(~k(a), :sessions_approve_session, "Always allow")
    |> Bindings.bind(~k(t), :sessions_approve_turn, "Allow this turn")
    |> Bindings.bind(~k(l), :sessions_approve_rule, "Trust commands like this")
    |> Bindings.bind(~k(=), :sessions_show_diff, "Show diff")
    |> Bindings.bind(~k(n), :sessions_deny, "Deny")
    |> Bindings.bind(~k(C-.), :sessions_act_menu, "Act on selected session")
    |> Bindings.bind(~k(g .), :sessions_act_menu, "Act on selected session")
    |> Bindings.bind(~k(q), :sessions_close, "Close sessions sidebar")
    |> Bindings.bind(~k(ESC), :sessions_escape, "Clear filter or close")
  end
end
