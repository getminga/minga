defmodule Minga.Editing.Model.CUASelectionLaws do
  # Lynx launches Lake to check the translated production key handler.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Editing.Model.CUA
  alias Minga.Mode.VisualState

  defp replaces_selection?(cp) do
    state = CUA.from_editor(:visual, %VisualState{visual_type: :char, visual_anchor: {4, 2}})
    text = <<cp::utf8>>

    match?(
      {:cua, [{:replace_selection, ^text}], %CUA{selection: nil}},
      CUA.process_key(state, {cp, 0})
    )
  end

  laws "selected text is replaced by one edit, never by a cut followed by insertion" do
    law(
      printable_replacement(cp),
      requires: is_integer(cp) and cp >= 32 and cp <= 126,
      expects: replaces_selection?(cp),
      proof: ~LEAN"""
      cases cp <;>
        simp [«printable_replacement:requires/1», Erlang.erlang.«is_integer/1»,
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
        have all : ∀ i : Fin 95, «printable_replacement:ensures/1»
            (.integer (32 + Int.ofNat i.val)) = .ok Lynx.Term.true := by
          set_option maxRecDepth 4096 in
            repeat first | exact fun i : Fin 0 => i.elim0 | refine Fin.cases (by rfl) ?_
        let i : Fin 95 := ⟨(n - 32).toNat, by omega⟩
        have same : 32 + Int.ofNat i.val = n := by dsimp [i]; omega
        simpa only [same] using all i
      """
    )
  end
end
