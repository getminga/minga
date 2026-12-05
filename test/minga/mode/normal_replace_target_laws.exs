defmodule Minga.Mode.NormalReplaceTargetLaws do
  # Lynx launches Lake for the translated production mode handler.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.Normal
  alias Minga.Mode.State

  {:continue, pending} = Normal.handle_key({?r, 0}, %State{})
  @pending pending

  defp literal_target?(cp) do
    text = <<cp::utf8>>

    match?(
      {:execute, {:replace_char, ^text, 1}, %State{pending: nil, count: nil}},
      Normal.handle_key({cp, 0}, @pending)
    )
  end

  laws "a replacement target cannot become a delete operator or open the leader menu" do
    cutoff(Access)
    cutoff(Enum)
    cutoff(&Minga.Keymap.Bindings.format_key/1)

    law(
      counted_delete_letter(count),
      requires: is_integer(count) and count > 0,
      expects:
        match?(
          {:execute, {:replace_char, "d", ^count}, %State{pending: nil, count: nil}},
          Normal.handle_key({?d, 0}, %{@pending | count: count})
        ),
      proof: ~LEAN"""
      cases count <;>
        simp [«counted_delete_letter:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        change Lynx.Except.guard
          (Erlang.erlang.«=:=/2» (.integer n) (.integer n))
          (fun _ => pure Lynx.Term.true) (fun _ => pure Lynx.Term.false) = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )

    law(
      printable_ascii_target(cp),
      requires: is_integer(cp) and cp >= 32 and cp <= 126,
      expects: literal_target?(cp),
      proof: ~LEAN"""
      cases cp <;>
        simp [«printable_ascii_target:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        have low : 32 ≤ n := by
          by_cases h : 32 ≤ n
          · exact h
          · simp [h] at requires
        have high : n ≤ 126 := by
          by_cases h : n ≤ 126
          · exact h
          · simp [low, h] at requires
        have all : ∀ i : Fin 95, «printable_ascii_target:ensures/1»
            (.integer (32 + Int.ofNat i.val)) = .ok Lynx.Term.true := by
          set_option maxRecDepth 4096 in
            repeat first | exact fun i : Fin 0 => i.elim0 | refine Fin.cases (by rfl) ?_
        let i : Fin 95 := ⟨(n - 32).toNat, by omega⟩
        have same : 32 + Int.ofNat i.val = n := by dsimp [i]; omega
        simpa only [same] using all i
      """
    )

    law(
      space_is_literal(),
      expects:
        match?(
          {:execute, {:replace_char, " ", 1}, %State{pending: nil, count: nil, leader_node: nil}},
          Normal.handle_key({32, 0}, @pending)
        ),
      proof: ~LEAN"rfl"
    )
  end
end
