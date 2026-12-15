defmodule Minga.Keymap.Scope.Tasks do
  @moduledoc """
  Keymap scope for `*minga-tasks*`, the tasks drawer.

  The drawer is a special buffer: nothing in it takes typed text, so single letters act (design rule 3). `j` / `k` and the arrows move or scroll, `y` `a` `t` `n` answer the selected task's approval the way the conversation does and `=` shows what it would change, `c` starts a new task, `r` retries, `o` shows output, `i` inspects, `x` stops after asking, `↩` opens the conversation, and `q` or `esc` steps back, then closes. In output, `]]` / `[[` move between file:line references, `↩` opens the offered location, and `f` drafts a fix for the captured failure. `n` is deny, so a new task is `c`. Leader sequences still reach `SPC`.

  `MingaEditor.Input.TasksDrawer` resolves keys here while the drawer has the keyboard, so user overrides for `{:tasks, :normal}` apply.
  """

  # Like a picker's or a prompt's, these keys resolve only in their own handler.
  # The drawer is never the workspace scope.
  use Minga.Keymap.Scope.Builder,
    name: :tasks,
    display_name: "Agents",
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
  def keymap(state, context) when state in [:normal, :cua] do
    case Keyword.get(context, :tasks_view) do
      {:output, _} ->
        trie()
        |> Bindings.bind(~k(f), :tasks_ask_fix, "Ask Minga to fix")
        |> Bindings.bind(~k(] ]), :tasks_next_reference, "Next reference")
        |> Bindings.bind(~k([ [), :tasks_prev_reference, "Previous reference")

      _ ->
        trie()
    end
  end

  def keymap(_state, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Minga.Keymap.Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Agents",
       [
         {"j / k", "Move"},
         {"/", "Filter agents"},
         {"y", "Allow once"},
         {"a", "Always: for this session, or for this project on a command rule"},
         {"l", "Trust commands like this for the session"},
         {"t", "This turn"},
         {"n", "Deny"},
         {"=", "Show the request's diff"},
         {"c", "New background agent"},
         {"r",
          "Retry a waiting agent or failed start, or continue a stopped agent, when offered"},
         {"o", "Output"},
         {"i", "Inspect"},
         {"x", "Stop, after asking"},
         {"↩", "Open the agent, or review a done agent"},
         {"]h / [h", "Next / previous change in a diff"},
         {"q / esc", "Back, then close"}
       ]},
      {"Agent output",
       [
         {"j / k", "Scroll"},
         {"]] / [[", "Next / previous file:line reference"},
         {"↩", "Open offered file:line"},
         {"f", "Ask Minga to fix the failed agent"}
       ]}
    ]
  end

  @spec trie() :: Bindings.node_t()
  defp trie do
    Bindings.new()
    |> Bindings.bind(~k(j), :tasks_next, "Next agent")
    |> Bindings.bind(~k(k), :tasks_prev, "Previous agent")
    |> Bindings.bind([{@arrow_down, 0}], :tasks_next, "Next agent")
    |> Bindings.bind([{@arrow_down_mac, 0}], :tasks_next, "Next agent")
    |> Bindings.bind([{@arrow_up, 0}], :tasks_prev, "Previous agent")
    |> Bindings.bind([{@arrow_up_mac, 0}], :tasks_prev, "Previous agent")
    |> Bindings.bind(~k(/), :tasks_filter, "Filter agents")
    |> Bindings.bind(~k(y), :tasks_approve, "Allow once")
    |> Bindings.bind(~k(a), :tasks_approve_session, "Always (this session, or this project)")
    |> Bindings.bind(~k(t), :tasks_approve_turn, "This turn")
    |> Bindings.bind(~k(l), :tasks_approve_rule, "Trust commands like this")
    |> Bindings.bind(~k(n), :tasks_deny, "Deny")
    |> Bindings.bind(~k(=), :tasks_show_diff, "Show diff")
    |> Bindings.bind(~k(c), :tasks_new, "New background agent")
    |> Bindings.bind(~k(r), :tasks_retry, "Retry or continue when offered")
    |> Bindings.bind(~k(o), :tasks_output, "Output")
    |> Bindings.bind(~k(i), :tasks_inspect, "Inspect")
    |> Bindings.bind(~k(x), :tasks_stop, "Stop")
    |> Bindings.bind(~k(RET), :tasks_open, "Open")
    |> Bindings.bind(~k(g .), :tasks_act_menu, "Act on the selected agent")
    |> Bindings.bind(~k(] h), :tasks_next_change, "Next change")
    |> Bindings.bind(~k([ h), :tasks_prev_change, "Previous change")
    |> Bindings.bind(~k(q), :tasks_back, "Back or close")
    |> Bindings.bind(~k(ESC), :tasks_clear_filter, "Clear filter or go back")
  end
end
