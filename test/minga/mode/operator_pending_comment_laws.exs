defmodule Minga.Mode.OperatorPendingCommentLaws do
  # Lynx launches Lake for each law and therefore cannot run in an async ExUnit case.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.OperatorPending
  alias Minga.Mode.OperatorPendingState

  defp matches_comment(left, right, expected) do
    match?(
      {:execute_then_transition, [{:comment_line, ^expected}], :normal,
       %Minga.Mode.State{count: nil}},
      OperatorPending.handle_key(
        {?c, 0},
        %OperatorPendingState{operator: :comment, op_count: left, count: right}
      )
    )
  end

  laws "combined comment counts select one range" do
    cutoff(Minga.Mode.TextObjectKeys)
    termination_suffix(&List.duplicate/3, ~LEAN"partial_fixpoint")

    law(
      counted_comment(left, right),
      requires: is_integer(left) and is_integer(right) and left > 0 and right > 0,
      expects: matches_comment(left, right, left * right),
      proof: ~LEAN"""
      cases left <;> cases right <;>
        simp [«counted_comment:requires/2», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer.integer l r =>
        change Lynx.Except.guard
          (Erlang.erlang.«=:=/2» (.integer (l * r)) (.integer (l * r)))
          (fun _ => pure Lynx.Term.true) (fun _ => pure Lynx.Term.false) = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )
  end
end
