defmodule Minga.Keymap.Scope.Output do
  @moduledoc """
  Keyboard navigation and filtering in the focused Messages / Output bottom drawer (`SPC b m` / `SPC b W`).

  `j` / `k` and the arrows move the selection, `↩` visits a row's source file when present, `G` jumps to the latest entry, `H` holds the scroll position, `/` / `l` / `s` / `r` filter and reset, `+` / `-` resize the drawer, `g.` opens the Act Menu on the selected row, and `q` closes the drawer (`esc` also closes in CUA mode).
  """

  use Minga.Keymap.Scope.Builder, name: :output, display_name: "Messages / Output", modal: true

  alias Minga.Keymap.Bindings
  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def keymap(:normal, _context), do: base_trie()

  def keymap(:cua, _context) do
    base_trie()
    |> Bindings.bind(~k(ESC), :output_close, "Close")
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Messages / Output",
       [
         {"j / k", "Move"},
         {"↩", "Visit source"},
         {"G", "Jump to latest"},
         {"H", "Hold scroll position"},
         {"/", "Filter text"},
         {"l / s", "Filter levels / sources"},
         {"r", "Reset filters"},
         {"+ / -", "Resize drawer"},
         {"g.", "Open Actions menu"},
         {"q", "Close"}
       ]}
    ]
  end

  @spec base_trie() :: Bindings.node_t()
  defp base_trie do
    Bindings.new()
    |> Bindings.bind(~k(j), :output_next, "Next row")
    |> Bindings.bind(~k(k), :output_previous, "Previous row")
    |> Bindings.bind([{57_353, 0}], :output_next, "Next row")
    |> Bindings.bind([{0xF701, 0}], :output_next, "Next row")
    |> Bindings.bind([{57_352, 0}], :output_previous, "Previous row")
    |> Bindings.bind([{0xF700, 0}], :output_previous, "Previous row")
    |> Bindings.bind(~k(RET), :output_visit, "Visit source")
    |> Bindings.bind([{10, 0}], :output_visit, "Visit source")
    |> Bindings.bind(~k(G), :output_latest, "Jump to latest")
    |> Bindings.bind(~k(H), :output_hold, "Hold scroll position")
    |> Bindings.bind(~k(r), :output_reset_filters, "Reset filters")
    |> Bindings.bind(~k(R), :output_reset_filters, "Reset filters")
    |> Bindings.bind(~k(+), :output_grow, "Grow drawer")
    |> Bindings.bind(~k(-), :output_shrink, "Shrink drawer")
    |> Bindings.bind(~k(/), :output_query, "Filter text")
    |> Bindings.bind(~k(l), :output_levels, "Filter levels")
    |> Bindings.bind(~k(s), :output_subsystems, "Filter sources")
    |> Bindings.bind(~k(g .), :output_act_menu, "Act on selected message")
    |> Bindings.bind(~k(q), :output_close, "Close")
  end
end
