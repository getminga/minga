defmodule Minga.Mode.VisualInputBoundaryLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Mode
  alias Minga.Mode.VisualState

  @moduletag timeout: 120_000

  laws "discard unfinished Visual input without discarding the selection" do
    law(clear_prefix(source, count, leader, prefix, modifier),
      expects:
        Mode.clear_pending(%VisualState{
          visual_type: :line,
          visual_anchor: {7, 3},
          anchor_source: source,
          count: count,
          leader_node: leader,
          leader_keys: ["SPC"],
          leader_stack: [leader],
          pending_g: prefix,
          text_object_modifier: modifier
        }) ===
          %VisualState{
            filetype: :text,
            visual_type: :line,
            visual_anchor: {7, 3},
            anchor_source: source,
            mode_trie: nil,
            leader_trie: nil
          },
      proof: ~LEAN"""
      change (Erlang.erlang.«=:=/2» _ _) = _
      simp only [Erlang.erlang.«=:=/2», Lynx.Term.equalExact_eq_decide, decide_eq_true_eq,
        Lynx.Term.compareExact_self, ite_true, Lynx.Term.true]
      """
    )
  end
end
