module
prelude
public import Expected
import Anneal.MirWp
import Anneal.AiPcc.MirPcc

namespace Proof

open Trusted.MirAst Trusted.MirSemantics Anneal.MirWp Anneal.AiPcc

/-- The single-frame state at block `b`, statement `i`, with locals `ls`. -/
private noncomputable def st (b i : Nat) (ls : List LocalSlot) : State :=
  { frames := [{ defId := 0, blockIdx := b, stmtIdx := i, locals := ls }]
    callerMem := ⟨[]⟩, mem := entryMemory }

private theorem write_u32_ok {ls ls' : List LocalSlot} {lid : LocalId}
    {v : Val} {old : Option Val}
    (hCheck : checkVal v (.int .i32 false) = true)
    (hOld : Trusted.MirSemantics.getElem? ls lid = some (.immediate old))
    (hSet : Trusted.MirSemantics.setElem? ls lid (.immediate (some v)) = some ls') :
    writePlace ls entryMemory lid (.int .i32 false) v = .ok (ls', entryMemory) := by
  unfold writePlace
  rw [ite_bool_false (by rw [hCheck]; rfl), hOld, hSet]

/-- One `_lid = copy _src` step on a `u32` local. -/
private theorem copy_step {b i : Nat} {ls ls' : List LocalSlot} {lid : LocalId} {v : Val}
    {old : Option Val}
    (hCheck : checkVal v (.int .i32 false) = true)
    (hOld : Trusted.MirSemantics.getElem? ls lid = some (.immediate old))
    (hSet : Trusted.MirSemantics.setElem? ls lid (.immediate (some v)) = some ls')
    (hStep : evalStep (entryProgForBody Captured.program 0) 0 (st b i ls) =
      (match writePlace ls entryMemory lid (.int .i32 false) v with
        | .error k => StepResult.fault k
        | .ok (ls, m) => StepResult.step ({
            frames := [{ defId := 0, blockIdx := b, stmtIdx := i + 1, locals := ls }]
            callerMem := ⟨[]⟩, mem := m } : State))) :
    evalStep (entryProgForBody Captured.program 0) 0 (st b i ls) = .step (st b (i + 1) ls') := by
  rw [hStep, write_u32_ok hCheck hOld hSet]
  rfl

private theorem exec_status (g s sg ss : BitVec 128)
    (hg : truncateBits .i32 g = g) (hs : truncateBits .i32 s = s)
    (hsg : truncateBits .i32 sg = sg) (hss : truncateBits .i32 ss = ss) :
    execProg (entryProgForBody Captured.program 0) 40
      { args := [Spec.u32 g, Spec.u32 s, Spec.u32 sg, Spec.u32 ss] }
      (fun out => out = .returned ⟨.bool (decodeScalar ⟨.i32, false, sg⟩ == decodeScalar ⟨.i32, false, g⟩ &&
          decodeScalar ⟨.i32, false, ss⟩ == decodeScalar ⟨.i32, false, s⟩), ⟨[]⟩⟩) := by
  have cg : checkVal (Spec.u32 g) (.int .i32 false) = true := checkVal_int_iff.mpr ⟨g, rfl, hg⟩
  have cs : checkVal (Spec.u32 s) (.int .i32 false) = true := checkVal_int_iff.mpr ⟨s, rfl, hs⟩
  have csg : checkVal (Spec.u32 sg) (.int .i32 false) = true := checkVal_int_iff.mpr ⟨sg, rfl, hsg⟩
  have css : checkVal (Spec.u32 ss) (.int .i32 false) = true := checkVal_int_iff.mpr ⟨ss, rfl, hss⟩
  have hValid : ValidEntryArgs Captured.body_0 [Spec.u32 g, Spec.u32 s, Spec.u32 sg, Spec.u32 ss] := by
    unfold ValidEntryArgs
    change checkArgsMatch [Spec.u32 g, Spec.u32 s, Spec.u32 sg, Spec.u32 ss]
      [.int .i32 false, .int .i32 false, .int .i32 false, .int .i32 false] = true
    rw [checkArgsMatch_cons_iff]
    refine ⟨_, _, rfl, cg, ?_⟩
    rw [checkArgsMatch_cons_iff]
    refine ⟨_, _, rfl, cs, ?_⟩
    rw [checkArgsMatch_cons_iff]
    refine ⟨_, _, rfl, csg, ?_⟩
    rw [checkArgsMatch_cons_iff]
    exact ⟨_, _, rfl, css, rfl⟩
  let G := Spec.u32 g
  let S := Spec.u32 s
  let SG := Spec.u32 sg
  let SS := Spec.u32 ss
  let n : LocalSlot := .immediate none
  let d : LocalSlot := .dead
  unfold execProg
  rw [initState_entryProgForBody rfl rfl hValid]
  show execOutcomeState _ _ _ 40 (st 0 0 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), d, d, d, d, d])
  -- bb0: StorageLive(_5); StorageLive(_6); _6 = copy _3; StorageLive(_7); _7 = copy _1
  refine stepV1_exec_step (s' := st 0 1 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), n, d, d, d, d]) rfl ?_
  refine stepV1_exec_step (s' := st 0 2 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), n, n, d, d, d]) rfl ?_
  refine stepV1_exec_step (s' := st 0 3 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), n, .immediate (some SG), d, d, d])
    (copy_step csg rfl rfl rfl) ?_
  refine stepV1_exec_step (s' := st 0 4 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), n, .immediate (some SG), n, d, d]) rfl ?_
  refine stepV1_exec_step (s' := st 0 5 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS), n, .immediate (some SG), .immediate (some G), d, d])
    (copy_step cg rfl rfl rfl) ?_
  -- _5 = Eq(move _6, move _7)
  refine stepV1_exec_step (s' := st 0 6 [n, .immediate (some G), .immediate (some S),
    .immediate (some SG), .immediate (some SS),
    .immediate (some (.bool (decodeScalar ⟨.i32, false, sg⟩ == decodeScalar ⟨.i32, false, g⟩))),
    n, n, d, d]) rfl ?_
  -- switchInt(move _5): case on the first comparison
  generalize (decodeScalar ⟨.i32, false, sg⟩ == decodeScalar ⟨.i32, false, g⟩) = e1
  cases e1 with
  | false =>
    -- bb2: StorageDead(_7); StorageDead(_6); _0 = false; goto bb3; bb3: StorageDead(_5); return
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    exact stepV1_exec_done rfl rfl
  | true =>
    -- bb1 (the switch moved _5 out): StorageDead(_7); StorageDead(_6); StorageLive(_8); _8 = copy _4
    refine stepV1_exec_step (s' := st 1 0 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, n, n, d, d]) rfl ?_
    refine stepV1_exec_step (s' := st 1 1 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, n, d, d, d]) rfl ?_
    refine stepV1_exec_step (s' := st 1 2 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, d, d, d, d]) rfl ?_
    refine stepV1_exec_step (s' := st 1 3 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, d, d, n, d]) rfl ?_
    refine stepV1_exec_step (s' := st 1 4 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, d, d, .immediate (some SS), d])
      (copy_step css rfl rfl rfl) ?_
    -- StorageLive(_9); _9 = copy _2
    refine stepV1_exec_step (s' := st 1 5 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, d, d, .immediate (some SS), n]) rfl ?_
    refine stepV1_exec_step (s' := st 1 6 [n, .immediate (some G), .immediate (some S),
      .immediate (some SG), .immediate (some SS), n, d, d, .immediate (some SS),
      .immediate (some S)]) (copy_step cs rfl rfl rfl) ?_
    -- _0 = Eq(move _8, move _9); StorageDead(_9); StorageDead(_8); goto bb3
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    refine stepV1_exec_step rfl ?_
    -- bb3: StorageDead(_5); return
    refine stepV1_exec_step rfl ?_
    exact stepV1_exec_done rfl rfl

public theorem verify : Expected.claim := by
  refine ⟨rfl, rfl, rfl, rfl, rfl, rfl, ?_, ?_⟩
  · intro defId body hBody
    cases defId with
    | zero =>
      injection hBody with hEq
      subst hEq
      exact AutoProve.bodyVerified_of_autoVerifyAcyclic rfl rfl rfl
    | succ _ => cases hBody
  · refine ⟨Captured.body_0, rfl, fun g s sg ss hg hs hsg hss => ?_⟩
    have h := spec_and_behavior_of_wp_eq (wpProg_of_execProg (exec_status g s sg ss hg hs hsg hss))
    exact ⟨h.2.2.2 _ rfl, h.2.2.1, h.2.1⟩

end Proof
