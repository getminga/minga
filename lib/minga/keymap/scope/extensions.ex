defmodule Minga.Keymap.Scope.Extensions do
  @moduledoc """
  Keyboard navigation and row actions in the focused Extensions bottom drawer (`SPC h e l`).

  `j` / `k` and the arrows move the highlight, `↩` opens installer output or shows details, `o` opens output, `r` retries a failed install, `u` checks for updates, `e` opens your config, `1`/`2`/`3` (or `a`/`i`/`f`) and `Tab` filter by status, `g.` opens the Act Menu on the selected extension, and `q` or `esc` closes the drawer.
  """

  use Minga.Keymap.Scope.Builder, name: :extensions, display_name: "Extensions", modal: true

  alias Minga.Keymap.Bindings
  import Minga.Keymap.Sigil

  @impl true
  @spec keymap(Minga.Keymap.Scope.vim_state(), Minga.Keymap.Scope.context()) :: Bindings.node_t()
  def keymap(state, _context) when state in [:normal, :cua] do
    Bindings.new()
    |> Bindings.bind(~k(j), :extensions_next, "Next row")
    |> Bindings.bind(~k(k), :extensions_previous, "Previous row")
    |> Bindings.bind([{57_353, 0}], :extensions_next, "Next row")
    |> Bindings.bind([{0xF701, 0}], :extensions_next, "Next row")
    |> Bindings.bind([{57_352, 0}], :extensions_previous, "Previous row")
    |> Bindings.bind([{0xF700, 0}], :extensions_previous, "Previous row")
    |> Bindings.bind(~k(RET), :extensions_activate, "Open output or show details")
    |> Bindings.bind(~k(o), :extensions_output, "Show output")
    |> Bindings.bind(~k(r), :extensions_retry, "Retry failed install")
    |> Bindings.bind(~k(u), :extensions_update, "Check for updates")
    |> Bindings.bind(~k(e), :extensions_config, "Open config")
    |> Bindings.bind(~k(1), :extensions_filter_all, "Show all extensions")
    |> Bindings.bind(~k(a), :extensions_filter_all, "Show all extensions")
    |> Bindings.bind(~k(2), :extensions_filter_installing, "Show installing extensions")
    |> Bindings.bind(~k(i), :extensions_filter_installing, "Show installing extensions")
    |> Bindings.bind(~k(3), :extensions_filter_failed, "Show failed extensions")
    |> Bindings.bind(~k(f), :extensions_filter_failed, "Show failed extensions")
    |> Bindings.bind(~k(TAB), :extensions_cycle_filter, "Cycle filter")
    |> Bindings.bind(~k(g .), :extensions_act_menu, "Act on selected extension")
    |> Bindings.bind(~k(q), :extensions_close, "Close")
    |> Bindings.bind(~k(ESC), :extensions_close, "Close")
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Extensions",
       [
         {"j / k", "Move"},
         {"↩", "Open output or show details"},
         {"o", "Show output"},
         {"r", "Retry failed install"},
         {"u", "Check for updates"},
         {"e", "Open config"},
         {"1 / 2 / 3", "Filter: All / Installing / Failed"},
         {"Tab", "Cycle filter"},
         {"g.", "Open Actions menu"},
         {"q / esc", "Close"}
       ]}
    ]
  end
end
