defmodule Minga.Keymap.Scope.TaskReview do
  @moduledoc "Bindings for the focused task review buffer."

  use Minga.Keymap.Scope.Builder, name: :task_review, display_name: "Task Review"

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Scope

  import Minga.Keymap.Sigil

  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_up_mac 0xF700
  @arrow_down_mac 0xF701

  @entries [
    {~k(y), :task_review_keep, "Keep change"},
    {~k(n), :task_review_reject, "Reject change"},
    {~k(s), :task_review_skip_file, "Skip to next file"},
    {~k(=), :task_review_diff, "Toggle inline diff"},
    {~k(Y), :task_review_keep_all, "Keep all changes"},
    {~k(N), :task_review_reject_all, "Reject remaining changes"},
    {~k(E), :task_review_expand_all, "Expand all files"},
    {~k(C), :task_review_collapse_settled, "Collapse settled"},
    {~k(] F), :timeline_browse_files, "Browse all changed files"},
    {~k(j), :task_review_step_down, "Next row"},
    {~k(k), :task_review_step_up, "Previous row"},
    {[{@arrow_down, 0}], :task_review_step_down, "Next row"},
    {[{@arrow_down_mac, 0}], :task_review_step_down, "Next row"},
    {[{@arrow_up, 0}], :task_review_step_up, "Previous row"},
    {[{@arrow_up_mac, 0}], :task_review_step_up, "Previous row"},
    {~k(] h), :task_review_next, "Next change"},
    {~k([ h), :task_review_previous, "Previous change"},
    {~k(] q), :quickfix_next, "Next quickfix location"},
    {~k([ q), :quickfix_previous, "Previous quickfix location"},
    {~k(RET), :task_review_jump, "Go to change"},
    {~k(v), :task_review_verification, "View verification output"},
    {~k(TAB), :task_review_conversation, "Focus conversation"},
    {~k(q), :task_review_close, "Close review"},
    {~k(ESC), :task_review_escape, "Dismiss review or preview"}
  ]

  @impl true
  @spec keymap(Scope.vim_state(), Scope.context()) :: Bindings.node_t()
  def keymap(mode, _context) when mode in [:normal, :cua] do
    Enum.reduce(@entries, Bindings.new(), fn {keys, command, description}, trie ->
      Bindings.bind(trie, keys, command, description)
    end)
  end

  def keymap(_mode, _context), do: Bindings.new()

  @impl true
  @spec shared_keymap() :: Bindings.node_t()
  def shared_keymap, do: Bindings.new()

  @impl true
  @spec help_groups(atom()) :: [Scope.help_group()]
  def help_groups(_focus) do
    [
      {"Task Review",
       [
         {"y / n", "Keep or reject"},
         {"s", "Skip to next file"},
         {"=", "Toggle inline diff"},
         {"Y", "Keep all changes"},
         {"] F", "Browse all changed files"},
         {"]h / [h", "Move between changes"},
         {"↩", "Go to change"},
         {"v", "View verification output"},
         {"Tab", "Focus conversation"},
         {"q", "Close review"}
       ]}
    ]
  end
end
