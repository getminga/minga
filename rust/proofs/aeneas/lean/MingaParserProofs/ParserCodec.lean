module
public import MingaParserProofs.Parser.Funs
public import MingaProofs.Total
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

open Lean Elab Command in
/-- Stage the #5768 proofs before #4128 changes the translation. Only the complete legacy and
complete ancestor-chain shapes are accepted; a partial migration may not skip the new goals.
Scoped `unreachableTactic` settings account for the intentionally unselected syntax. The
selected declarations are still elaborated by Lean and checked by the same axiom audits. -/
elab "parser_protocol " shape:ident " {" cmds:command* "}" : command => do
  let env ← getEnv
  let old := env.contains `minga_parser_core.types.StructuralNavAction.Ancestor
  let request := env.contains `minga_parser_core.types.ParserCommand.RequestAncestorChain
  let reply := env.contains `minga_parser_core.types.ParserEvent.AncestorChainResult
  unless (old && !request && !reply) || (!old && request && reply) do
    throwError "expected the legacy parser protocol or the complete ancestor-chain protocol"
  let selected ← match shape.getId with
    | `legacy => pure old
    | `ancestor_chain => pure reply
    | _ => throwErrorAt shape "expected legacy or ancestor_chain"
  if selected then
    for cmd in cmds do elabCommand cmd

namespace minga_parser_core

/-! # Byte primitives, closed enums, and codec round-trips for `minga-parser-core`

Every reader in `codec.rs` is proved to return a value on every `Cursor`, including one whose public `pos` is past the end of `bytes`. Writers are proved to append the exact big-endian bytes when the output fits in `usize::MAX`, and the round-trip theorems prove each reader reads back what the matching writer wrote. Closed enums in `types.rs` are proved total and round-tripping. -/

/-! ## External standard-library models and `Vec` lemmas -/

@[step]
theorem core.option.OptionShared0T.copied.spec {T : Type} (inst : core.marker.Copy T) (o : Option T) :
    core.option.OptionShared0T.copied inst o ⦃ o' => o' = o ⦄ := by
  unfold core.option.OptionShared0T.copied
  simp

@[step]
theorem alloc.vec.Vec.reserve.spec {T : Type} (A : Type) (v : alloc.vec.Vec T) (n : Usize) :
    alloc.vec.Vec.reserve A v n ⦃ v' => v' = v ⦄ := by
  simp [alloc.vec.Vec.reserve]

@[step]
theorem slice_get_usize_spec {T : Type} (s : Slice T) (i : Usize) :
    core.slice.Slice.get (core.slice.index.SliceIndexUsizeSlice T) s i ⦃ o =>
      o = s.val[i.val]? ∧
      match o with
      | none => s.length ≤ i.val
      | some _ => i.val < s.length ⦄ := by
  simp only [core.slice.Slice.get, core.slice.index.Usize.get,
    WP.spec_ok, Slice.getElem?_Usize_eq, Slice.length, true_and]
  cases h : s.val[i.val]? with
  | none => exact List.getElem?_eq_none_iff.mp h
  | some v => exact (List.getElem?_eq_some_iff.mp h).1

@[step]
theorem vec_extend_from_slice_u8_spec (v : alloc.vec.Vec U8) (s : Slice U8)
    (h : v.length + s.length ≤ Usize.max) :
    alloc.vec.Vec.extend_from_slice core.clone.CloneU8 v s ⦃ v' =>
      v'.val = v.val ++ s.val ∧ v'.length = v.length + s.length ⦄ := by
  unfold alloc.vec.Vec.extend_from_slice
  simp only [h, ↓reduceDIte]
  apply WP.spec_bind (List.clone_spec (by intro x _; rfl))
  intro l hl
  simp [hl, alloc.vec.Vec.length]

@[simp, scalar_tac_simps]
theorem vec_with_capacity_length (T : Type) (n : Usize) :
    (alloc.vec.Vec.with_capacity T n).length = 0 := by
  simp [alloc.vec.Vec.with_capacity]

@[simp, scalar_tac_simps]
theorem vec_with_capacity_val (T : Type) (n : Usize) :
    (alloc.vec.Vec.with_capacity T n).val = [] := by
  simp [alloc.vec.Vec.with_capacity]

@[simp, scalar_tac_simps]
theorem vec_deref_length {T : Type} (v : alloc.vec.Vec T) :
    (alloc.vec.Vec.deref v).length = v.length := by
  simp [alloc.vec.Vec.deref, alloc.vec.Vec.length]

@[simp, scalar_tac_simps]
theorem vec_deref_val {T : Type} (v : alloc.vec.Vec T) :
    (alloc.vec.Vec.deref v).val = v.val := by
  simp [alloc.vec.Vec.deref]

/-- `usize::MAX` is at least `2^32 - 1`. -/
theorem usize_max_ge_u32_max : 4294967295 ≤ Usize.max := by
  simp only [Usize.max, Usize.numBits]
  rcases System.Platform.numBits_eq with h | h <;> simp [h]

/-- Widening a `u16` to `usize` keeps its value. -/
@[simp, scalar_tac_simps]
theorem u16_as_usize (x : U16) : (UScalar.cast .Usize x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  have := usize_max_ge_u32_max
  scalar_tac

/-- Widening a `u32` to `usize` keeps its value. -/
@[simp, scalar_tac_simps]
theorem u32_as_usize (x : U32) : (UScalar.cast .Usize x).val = x.val := by
  simp only [UScalar.cast_val_eq, UScalarTy.numBits]
  apply Nat.mod_eq_of_lt
  have := usize_max_ge_u32_max
  scalar_tac

/-! ## Cursor readers -/

@[step]
theorem codec.Cursor.new.spec (bytes : Slice U8) :
    codec.Cursor.new bytes ⦃ c => c.bytes = bytes ∧ c.pos.val = 0 ⦄ := by
  unfold codec.Cursor.new
  simp

@[step]
theorem codec.Cursor.is_at_end.spec (c : codec.Cursor) :
    codec.Cursor.is_at_end c ⦃ b => b = decide (c.bytes.length ≤ c.pos.val) ⦄ := by
  unfold codec.Cursor.is_at_end
  simp

@[step]
theorem codec.Cursor.remaining.spec (c : codec.Cursor) :
    codec.Cursor.remaining c ⦃ n => n.val = c.bytes.length - c.pos.val ⦄ := by
  unfold codec.Cursor.remaining
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.skip.spec (c : codec.Cursor) (len : Usize) :
    codec.Cursor.skip c len ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok _ => c.pos.val + len.val ≤ max c.pos.val c.bytes.length ∧ c'.pos.val = c.pos.val + len.val
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length - c.pos.val < len.val ⦄ := by
  unfold codec.Cursor.skip
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.Cursor.read_u8.spec (c : codec.Cursor) :
    codec.Cursor.read_u8 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok b => c.pos.val < c.bytes.length ∧ b = c.bytes.val[c.pos.val]! ∧ c'.pos.val = c.pos.val + 1
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length ≤ c.pos.val ⦄ := by
  unfold codec.Cursor.read_u8
  step*
  all_goals (simp_all; try grind)

@[simp, scalar_tac_simps]
abbrev codec.Cursor.ShortRead (c c' : codec.Cursor) (e : codec.ErrorKind) (width : Nat) : Prop :=
  e = .UnexpectedEnd ∧ c.bytes.length < c.pos.val + width ∧
    c.pos.val ≤ c'.pos.val ∧ c'.pos.val ≤ max c.pos.val c.bytes.length

@[step]
theorem codec.Cursor.read_u16.spec (c : codec.Cursor) :
    codec.Cursor.read_u16 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok v => c.pos.val + 2 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 2 ∧
          v.bv = (BitVec.fromBEBytes
            [(c.bytes.val.drop c.pos.val).head!.bv, (c.bytes.val.drop (c.pos.val + 1)).head!.bv]).cast (by simp)
      | .Err e => codec.Cursor.ShortRead c c' e 2 ⦄ := by
  unfold codec.Cursor.read_u16
  step*
  all_goals (simp_all; try scalar_tac)
  constructor
  · scalar_tac
  · have h0 : c.pos.val < c.bytes.val.length := by scalar_tac
    have h1 : c.pos.val + 1 < c.bytes.val.length := by scalar_tac
    apply BitVec.eq_of_toNat_eq
    simp only [BitVec.toNat_cast]
    rw [List.drop_eq_getElem_cons h0, List.drop_eq_getElem_cons h1]
    refine congrArg (fun l : List Byte => (BitVec.fromBEBytes l).toNat) ?_
    have ha : (↑(Array.make 2#usize [i3, i5] (by simp)) : List U8) = [i3, i5] := rfl
    rw [ha, i3_post, i5_post]
    simp only [List.map]
    rfl

@[step]
theorem codec.Cursor.read_u32.spec (c : codec.Cursor) :
    codec.Cursor.read_u32 c ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok v => c.pos.val + 4 ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 4 ∧
          v.bv = (BitVec.fromBEBytes
            [(c.bytes.val.drop c.pos.val).head!.bv, (c.bytes.val.drop (c.pos.val + 1)).head!.bv,
             (c.bytes.val.drop (c.pos.val + 2)).head!.bv, (c.bytes.val.drop (c.pos.val + 3)).head!.bv]).cast (by simp)
      | .Err e => codec.Cursor.ShortRead c c' e 4 ⦄ := by
  unfold codec.Cursor.read_u32
  step*
  all_goals (simp_all; try scalar_tac)
  constructor
  · scalar_tac
  · have h0 : c.pos.val < c.bytes.val.length := by scalar_tac
    have h1 : c.pos.val + 1 < c.bytes.val.length := by scalar_tac
    have h2 : c.pos.val + 2 < c.bytes.val.length := by scalar_tac
    have h3 : c.pos.val + 3 < c.bytes.val.length := by scalar_tac
    apply BitVec.eq_of_toNat_eq
    simp only [BitVec.toNat_cast]
    rw [List.drop_eq_getElem_cons h0, List.drop_eq_getElem_cons h1,
      List.drop_eq_getElem_cons h2, List.drop_eq_getElem_cons h3]
    refine congrArg (fun l : List Byte => (BitVec.fromBEBytes l).toNat) ?_
    have ha : (↑(Array.make 4#usize [i3, i5, i7, i9] (by simp)) : List U8) = [i3, i5, i7, i9] := rfl
    rw [ha, i3_post, i5_post, i7_post, i9_post]
    simp only [List.map]
    rfl

@[step]
theorem codec.Cursor.read_slice.spec (c : codec.Cursor) (len : Usize)
    (hpos : len.val = 0 → c.pos.val ≤ c.bytes.length) :
    codec.Cursor.read_slice c len ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok s => c.pos.val + len.val ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + len.val ∧
          s.length = len.val ∧ s.val = (c.bytes.val.drop c.pos.val).take len.val
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length - c.pos.val < len.val ⦄ := by
  unfold codec.Cursor.read_slice
  step*
  all_goals (simp_all [Slice.length]; try scalar_tac)
  have hle : c.pos.val + len.val ≤ c.bytes.val.length := by
    by_cases hzero : len.val = 0
    · have := hpos hzero; omega
    · scalar_tac
  refine ⟨hle, ?_⟩
  simp [List.slice]

@[step]
theorem codec.Cursor.read_bytes.spec (c : codec.Cursor) (len : Usize)
    (hpos : len.val = 0 → c.pos.val ≤ c.bytes.length) :
    codec.Cursor.read_bytes c len ⦃ r c' =>
      c'.bytes = c.bytes ∧
      match r with
      | .Ok out => c.pos.val + len.val ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + len.val ∧
          out.length = len.val ∧ out.val = (c.bytes.val.drop c.pos.val).take len.val
      | .Err e => e = .UnexpectedEnd ∧ c'.pos = c.pos ∧ c.bytes.length - c.pos.val < len.val ⦄ := by
  unfold codec.Cursor.read_bytes
  step*

@[simp, scalar_tac_simps]
abbrev codec.Cursor.Forward (c c' : codec.Cursor) : Prop :=
  c'.bytes = c.bytes ∧ c.pos.val ≤ c'.pos.val ∧ c'.pos.val ≤ max c.pos.val c.bytes.length

@[step]
theorem codec.Cursor.read_string16_slice.spec (c : codec.Cursor) :
    codec.Cursor.read_string16_slice c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧
      match r with
      | .Ok s => c.pos.val + 2 + s.length ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 2 + s.length
      | .Err _ => True ⦄ := by
  unfold codec.Cursor.read_string16_slice
  step*
  all_goals (first | (simp_all [Slice.length]; done) | (simp_all [Slice.length]; scalar_tac) | (simp_all [Slice.length]; split at * <;> simp_all <;> scalar_tac))

@[step]
theorem codec.Cursor.read_string32_slice.spec (c : codec.Cursor) :
    codec.Cursor.read_string32_slice c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧
      match r with
      | .Ok s => c.pos.val + 4 + s.length ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 4 + s.length
      | .Err _ => True ⦄ := by
  unfold codec.Cursor.read_string32_slice
  step*
  all_goals (first | (simp_all [Slice.length]; done) | (simp_all [Slice.length]; scalar_tac) | (simp_all [Slice.length]; split at * <;> simp_all <;> scalar_tac))

@[step]
theorem codec.Cursor.read_string16.spec (c : codec.Cursor) :
    codec.Cursor.read_string16 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧
      match r with
      | .Ok v => c.pos.val + 2 + v.length ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 2 + v.length
      | .Err _ => True ⦄ := by
  unfold codec.Cursor.read_string16
  step*
  all_goals (first | (simp_all [Slice.length]; done) | (simp_all [Slice.length]; scalar_tac) | (simp_all [Slice.length]; split at * <;> simp_all <;> scalar_tac))

@[step]
theorem codec.Cursor.read_string32.spec (c : codec.Cursor) :
    codec.Cursor.read_string32 c ⦃ r c' =>
      codec.Cursor.Forward c c' ∧
      match r with
      | .Ok v => c.pos.val + 4 + v.length ≤ c.bytes.length ∧ c'.pos.val = c.pos.val + 4 + v.length
      | .Err _ => True ⦄ := by
  unfold codec.Cursor.read_string32
  step*
  all_goals (first | (simp_all [Slice.length]; done) | (simp_all [Slice.length]; scalar_tac) | (simp_all [Slice.length]; split at * <;> simp_all <;> scalar_tac))

/-! ## Writers -/

@[step]
theorem codec.write_u8.spec (out : alloc.vec.Vec U8) (value : U8) (h : out.length + 1 ≤ Usize.max) :
    codec.write_u8 out value ⦃ out' =>
      out'.val = out.val ++ [value] ∧ out'.length = out.length + 1 ⦄ := by
  unfold codec.write_u8
  step*
  simp_all [alloc.vec.Vec.length]

@[step]
theorem codec.write_u16.spec (out : alloc.vec.Vec U8) (value : U16) (h : out.length + 2 ≤ Usize.max) :
    codec.write_u16 out value ⦃ out' =>
      out'.val = out.val ++ value.bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ∧
      out'.length = out.length + 2 ⦄ := by
  unfold codec.write_u16
  step*

@[step]
theorem codec.write_u32.spec (out : alloc.vec.Vec U8) (value : U32) (h : out.length + 4 ≤ Usize.max) :
    codec.write_u32 out value ⦃ out' =>
      out'.val = out.val ++ value.bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ∧
      out'.length = out.length + 4 ⦄ := by
  unfold codec.write_u32
  step*

@[step]
theorem codec.write_i32.spec (out : alloc.vec.Vec U8) (value : I32) (h : out.length + 4 ≤ Usize.max) :
    codec.write_i32 out value ⦃ out' =>
      out'.length = out.length + 4 ⦄ := by
  unfold codec.write_i32
  step*

@[step]
theorem codec.write_bytes.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + bytes.length ≤ Usize.max) :
    codec.write_bytes out bytes ⦃ out' =>
      out'.val = out.val ++ bytes.val ∧ out'.length = out.length + bytes.length ⦄ := by
  unfold codec.write_bytes
  step*

@[step]
theorem codec.write_count_u16.spec (out : alloc.vec.Vec U8) (len : Usize) (h : out.length + 2 ≤ Usize.max) :
    codec.write_count_u16 out len ⦃ r out' =>
      match r with
      | .Ok _ => len.val ≤ 65535 ∧
          out'.val = out.val ++ (UScalar.cast .U16 len).bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ∧
          out'.length = out.length + 2
      | .Err _ => out' = out ∧ 65535 < len.val ⦄ := by
  unfold codec.write_count_u16
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.write_count_u32.spec (out : alloc.vec.Vec U8) (len : Usize) (h : out.length + 4 ≤ Usize.max) :
    codec.write_count_u32 out len ⦃ r out' =>
      match r with
      | .Ok _ => len.val ≤ 4294967295 ∧
          out'.val = out.val ++ (UScalar.cast .U32 len).bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ∧
          out'.length = out.length + 4
      | .Err _ => out' = out ∧ 4294967295 < len.val ⦄ := by
  unfold codec.write_count_u32
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem codec.write_string16.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 2 + bytes.length ≤ Usize.max) :
    codec.write_string16 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => bytes.length ≤ 65535 ∧
          out'.val = out.val ++ (UScalar.cast .U16 (Slice.len bytes)).bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ++ bytes.val ∧
          out'.length = out.length + 2 + bytes.length
      | .Err _ => out' = out ∧ 65535 < bytes.length ⦄ := by
  unfold codec.write_string16
  step*

@[step]
theorem codec.write_string32.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 4 + bytes.length ≤ Usize.max) :
    codec.write_string32 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => bytes.length ≤ 4294967295 ∧
          out'.val = out.val ++ (UScalar.cast .U32 (Slice.len bytes)).bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) ++ bytes.val ∧
          out'.length = out.length + 4 + bytes.length
      | .Err _ => out' = out ∧ 4294967295 < bytes.length ⦄ := by
  unfold codec.write_string32
  step*

/-! ## Codec round-trips -/

/-- The bytes from `c.pos` to the end of `c.bytes` are `l`. -/
def codec.Cursor.Starts (c : codec.Cursor) (l : List U8) : Prop :=
  c.pos.val ≤ c.bytes.length ∧ c.bytes.val.drop c.pos.val = l

/-- `dec` reads `bs` back as `v` regardless of what precedes or follows `bs` in the slice. -/
def Reads {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (v : T) (bs : List U8) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bs ++ tail) →
    dec c ⦃ r c' => r = .Ok v ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄

theorem be16_roundtrip (v : U16) :
    ∃ b0 b1, v.bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) = [b0, b1] ∧
      (BitVec.fromBEBytes [b0.bv, b1.bv]).cast (by simp) = v.bv := by
  have hlen : v.bv.toBEBytes.length = 2 := by simp [BitVec.toBEBytes_length]
  match hb : v.bv.toBEBytes with
  | [x0, x1] =>
    refine ⟨⟨x0⟩, ⟨x1⟩, by simp, ?_⟩
    have hfrom := BitVec.fromLEBytes_toLEBytes (w := 16) (by decide) v.bv
    simp only [BitVec.toBEBytes] at hb
    have hrev : [x0, x1].reverse = v.bv.toLEBytes := by
      have := congrArg List.reverse hb
      simpa using this.symm
    apply BitVec.eq_of_toNat_eq
    have h1 := congrArg BitVec.toNat hfrom
    simp only [BitVec.toNat_cast] at h1 ⊢
    rw [← h1]
    unfold BitVec.fromBEBytes
    simp only [BitVec.toNat_cast]
    have h2 : (BitVec.fromLEBytes [x0, x1].reverse).toNat = (BitVec.fromLEBytes v.bv.toLEBytes).toNat :=
      congrArg (fun l => (BitVec.fromLEBytes l).toNat) hrev
    rw [h2, h1]
  | [] | [_] | _ :: _ :: _ :: _ => simp [hb] at hlen

theorem be32_roundtrip (v : U32) :
    ∃ b0 b1 b2 b3, v.bv.toBEBytes.map (@UScalar.mk UScalarTy.U8) = [b0, b1, b2, b3] ∧
      (BitVec.fromBEBytes [b0.bv, b1.bv, b2.bv, b3.bv]).cast (by simp) = v.bv := by
  have hlen : v.bv.toBEBytes.length = 4 := by simp [BitVec.toBEBytes_length]
  match hb : v.bv.toBEBytes with
  | [x0, x1, x2, x3] =>
    refine ⟨⟨x0⟩, ⟨x1⟩, ⟨x2⟩, ⟨x3⟩, by simp, ?_⟩
    have hfrom := BitVec.fromLEBytes_toLEBytes (w := 32) (by decide) v.bv
    simp only [BitVec.toBEBytes] at hb
    have hrev : [x0, x1, x2, x3].reverse = v.bv.toLEBytes := by
      have := congrArg List.reverse hb
      simpa using this.symm
    apply BitVec.eq_of_toNat_eq
    have h1 := congrArg BitVec.toNat hfrom
    simp only [BitVec.toNat_cast] at h1 ⊢
    unfold BitVec.fromBEBytes
    simp only [BitVec.toNat_cast]
    have h2 : (BitVec.fromLEBytes [x0, x1, x2, x3].reverse).toNat = (BitVec.fromLEBytes v.bv.toLEBytes).toNat :=
      congrArg (fun l => (BitVec.fromLEBytes l).toNat) hrev
    rw [h2, h1]
  | [] | [_] | [_, _] | [_, _, _] | _ :: _ :: _ :: _ :: _ :: _ => simp [hb] at hlen

theorem write_u8_reads_u8 (out : alloc.vec.Vec U8) (v : U8) (h : out.length + 1 ≤ Usize.max) :
    codec.write_u8 out v ⦃ out' => ∃ bs, out'.val = out.val ++ bs ∧ Reads codec.Cursor.read_u8 v bs ⦄ := by
  apply WP.spec_mono (codec.write_u8.spec out v h)
  intro out' ⟨hval, _⟩
  refine ⟨[v], hval, ?_⟩
  intro c tail ⟨hp, hd⟩
  apply WP.spec_mono (codec.Cursor.read_u8.spec c)
  intro ⟨r, c'⟩ ⟨hbytes, hpost⟩
  have hlt : c.pos.val < c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = ([v] ++ tail).length := congrArg List.length hd
    simp [Slice.length] at this ⊢; omega
  cases r with
  | Ok b =>
    simp only [hlt, true_and] at hpost
    have hdrop := List.drop_eq_getElem_cons (show c.pos.val < c.bytes.val.length by simpa [Slice.length] using hlt)
    rw [hd] at hdrop
    injection hdrop with h1 h2
    refine ⟨?_, hbytes, ?_, ?_⟩
    · have : b = v := by
        rw [hpost.1]
        simp only [getElem!_pos, show c.pos.val < c.bytes.val.length by simpa [Slice.length] using hlt]
        exact h1.symm
      rw [this]
    · simp only [hbytes, hpost.2, Slice.length] at hlt ⊢; omega
    · rw [hbytes, hpost.2]; simpa using h2.symm
  | Err e => simp [Slice.length] at hpost hlt; omega

theorem write_u16_reads_u16 (out : alloc.vec.Vec U8) (v : U16) (h : out.length + 2 ≤ Usize.max) :
    codec.write_u16 out v ⦃ out' => ∃ bs, out'.val = out.val ++ bs ∧ Reads codec.Cursor.read_u16 v bs ⦄ := by
  obtain ⟨b0, b1, hbs, hjoin⟩ := be16_roundtrip v
  apply WP.spec_mono (codec.write_u16.spec out v h)
  intro out' ⟨hval, _⟩
  refine ⟨[b0, b1], by rw [hval, hbs], ?_⟩
  intro c tail ⟨hp, hd⟩
  apply WP.spec_mono (codec.Cursor.read_u16.spec c)
  intro ⟨r, c'⟩ ⟨hbytes, hpost⟩
  have hlt : c.pos.val + 2 ≤ c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = ([b0, b1] ++ tail).length := congrArg List.length hd
    simp [Slice.length] at this ⊢; omega
  cases r with
  | Ok v' =>
    simp only [hlt, true_and] at hpost
    have h0 : c.pos.val < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h1 : c.pos.val + 1 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have hd0 := List.drop_eq_getElem_cons h0
    rw [hd] at hd0
    injection hd0 with eq0 hd1'
    have hd1 := List.drop_eq_getElem_cons h1
    rw [← hd1'] at hd1
    injection hd1 with eq1 htail
    have hbv : v'.bv = v.bv := by
      rw [hpost.2, hd, ← hd1', ← hjoin]
      rfl
    have hv' : v' = v := by simp [UScalar.eq_equiv_bv_eq, hbv]
    refine ⟨by rw [hv'], hbytes, ?_, ?_⟩
    · simp only [hbytes, hpost.1, Slice.length] at hlt ⊢; omega
    · rw [hbytes, hpost.1]; exact htail.symm
  | Err e => simp [codec.Cursor.ShortRead, Slice.length] at hpost hlt; omega

theorem write_u32_reads_u32 (out : alloc.vec.Vec U8) (v : U32) (h : out.length + 4 ≤ Usize.max) :
    codec.write_u32 out v ⦃ out' => ∃ bs, out'.val = out.val ++ bs ∧ Reads codec.Cursor.read_u32 v bs ⦄ := by
  obtain ⟨b0, b1, b2, b3, hbs, hjoin⟩ := be32_roundtrip v
  apply WP.spec_mono (codec.write_u32.spec out v h)
  intro out' ⟨hval, _⟩
  refine ⟨[b0, b1, b2, b3], by rw [hval, hbs], ?_⟩
  intro c tail ⟨hp, hd⟩
  apply WP.spec_mono (codec.Cursor.read_u32.spec c)
  intro ⟨r, c'⟩ ⟨hbytes, hpost⟩
  have hlt : c.pos.val + 4 ≤ c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = ([b0, b1, b2, b3] ++ tail).length := congrArg List.length hd
    simp [Slice.length] at this ⊢; omega
  cases r with
  | Ok v' =>
    simp only [hlt, true_and] at hpost
    have h0 : c.pos.val < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h1 : c.pos.val + 1 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h2 : c.pos.val + 2 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h3 : c.pos.val + 3 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have hd0 := List.drop_eq_getElem_cons h0; rw [hd] at hd0; injection hd0 with eq0 hd1'
    have hd1 := List.drop_eq_getElem_cons h1; rw [← hd1'] at hd1; injection hd1 with eq1 hd2'
    have hd2 := List.drop_eq_getElem_cons h2; rw [← hd2'] at hd2; injection hd2 with eq2 hd3'
    have hd3 := List.drop_eq_getElem_cons h3; rw [← hd3'] at hd3; injection hd3 with eq3 htail
    have hbv : v'.bv = v.bv := by
      rw [hpost.2, hd, ← hd1', ← hd2', ← hd3', ← hjoin]
      rfl
    have hv' : v' = v := by simp [UScalar.eq_equiv_bv_eq, hbv]
    refine ⟨by rw [hv'], hbytes, ?_, ?_⟩
    · simp only [hbytes, hpost.1, Slice.length] at hlt ⊢; omega
    · rw [hbytes, hpost.1]; exact htail.symm
  | Err e => simp [codec.Cursor.ShortRead, Slice.length] at hpost hlt; omega

theorem read_bytes_reads (v : Slice U8) :
    ∀ (c : codec.Cursor) (tail : List U8), c.Starts (v.val ++ tail) →
      codec.Cursor.read_bytes c (Slice.len v) ⦃ r c' =>
        (∃ out, r = .Ok out ∧ out.val = v.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄ := by
  intro c tail ⟨hp, hd⟩
  apply WP.spec_mono (codec.Cursor.read_bytes.spec c (Slice.len v) (fun _ => hp))
  intro ⟨r, c'⟩ ⟨hbytes, hpost⟩
  have hlen : c.pos.val + v.length ≤ c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = (v.val ++ tail).length := congrArg List.length hd
    simp [Slice.length] at *; omega
  have hle : v.length ≤ c.bytes.length - c.pos.val := by omega
  cases r with
  | Ok out =>
    simp only [Slice.len_val] at hpost
    refine ⟨⟨out, rfl, ?_⟩, hbytes, ?_, ?_⟩
    · rw [hpost.2.2.2, hd, List.take_left' (by simp [Slice.length])]
    · simp only [hbytes, hpost.2.1, Slice.length] at hlen ⊢; omega
    · rw [hbytes, hpost.2.1, ← List.drop_drop, hd]
      simp [Slice.length]
  | Err e =>
    simp only [Slice.len_val, Slice.length] at hpost hle
    omega

theorem write_bytes_roundtrip (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + bytes.length ≤ Usize.max) :
    codec.write_bytes out bytes ⦃ out' =>
      out'.val = out.val ++ bytes.val ∧
      ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bytes.val ++ tail) →
        codec.Cursor.read_bytes c (Slice.len bytes) ⦃ r c' =>
          (∃ v, r = .Ok v ∧ v.val = bytes.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄ ⦄ := by
  apply WP.spec_mono (codec.write_bytes.spec out bytes h)
  intro out' ⟨hval, _⟩
  exact ⟨hval, read_bytes_reads bytes⟩

theorem codec.Cursor.read_string16.reads (bytes : Slice U8) (b0 b1 : U8)
    (hlen : bytes.length ≤ 65535)
    (hjoin : (BitVec.fromBEBytes [b0.bv, b1.bv]).cast (by simp) = (UScalar.cast .U16 (Slice.len bytes)).bv) :
    ∀ (c : codec.Cursor) (tail : List U8), c.Starts (([b0, b1] ++ bytes.val) ++ tail) →
      codec.Cursor.read_string16 c ⦃ r c' =>
        (∃ v, r = .Ok v ∧ v.val = bytes.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄ := by
  intro c tail ⟨hp, hd⟩
  unfold codec.Cursor.read_string16
  refine WP.spec_bind (codec.Cursor.read_u16.spec c) ?_
  rintro ⟨r, c1⟩ ⟨hbytes, hpost⟩
  have hlt : c.pos.val + 2 ≤ c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = (([b0, b1] ++ bytes.val) ++ tail).length :=
      congrArg List.length hd
    simp [Slice.length] at this ⊢; omega
  cases r with
  | Err e => simp [codec.Cursor.ShortRead, Slice.length] at hpost hlt; omega
  | Ok len16 =>
    simp only [hlt, true_and] at hpost
    have h0 : c.pos.val < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h1 : c.pos.val + 1 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have hd0 := List.drop_eq_getElem_cons h0; rw [hd] at hd0; injection hd0 with eq0 hd1'
    have hd1 := List.drop_eq_getElem_cons h1; rw [← hd1'] at hd1; injection hd1 with eq1 hrest
    have hbv : len16.bv = (UScalar.cast .U16 (Slice.len bytes)).bv := by
      rw [hpost.2, hd, ← hd1', ← hjoin]
      rfl
    have hval : (UScalar.cast .Usize len16).val = bytes.length := by
      have hlen16 : len16.val = bytes.length := by
        have hcast : (UScalar.cast .U16 (Slice.len bytes)).val = bytes.length := by
          simp only [UScalar.cast_val_eq, UScalarTy.numBits, Slice.len_val, Slice.length]
          simp only [Slice.length] at hlen
          exact Nat.mod_eq_of_lt (by omega)
        have heq : len16 = UScalar.cast .U16 (Slice.len bytes) := by
          simp [UScalar.eq_equiv_bv_eq, hbv]
        rw [heq, hcast]
      simp [hlen16]
    have hcast_eq : UScalar.cast .Usize len16 = Slice.len bytes := by
      apply UScalar.eq_of_val_eq
      simp [hval]
    have hc1 : c1.Starts (bytes.val ++ tail) := by
      refine ⟨?_, ?_⟩
      · simp only [hbytes, hpost.1, Slice.length] at hlt ⊢; omega
      · rw [hbytes, hpost.1]; simpa using hrest.symm
    step
    rw [c', hcast_eq]
    simpa [hbytes] using read_bytes_reads bytes c1 tail hc1

theorem write_string16_roundtrip (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 2 + bytes.length ≤ Usize.max) :
    codec.write_string16 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => ∃ bs, out'.val = out.val ++ bs ∧
          ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bs ++ tail) →
            codec.Cursor.read_string16 c ⦃ r' c' =>
              (∃ v, r' = .Ok v ∧ v.val = bytes.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄
      | .Err _ => out' = out ∧ 65535 < bytes.length ⦄ := by
  apply WP.spec_mono (codec.write_string16.spec out bytes h)
  intro ⟨r, out'⟩ hpost
  cases r with
  | Err e => exact hpost
  | Ok u =>
    rcases hpost with ⟨hlen, hval, _⟩
    obtain ⟨b0, b1, hbs, hjoin⟩ := be16_roundtrip (UScalar.cast .U16 (Slice.len bytes))
    refine ⟨[b0, b1] ++ bytes.val, by rw [hval, ← hbs, List.append_assoc], ?_⟩
    exact codec.Cursor.read_string16.reads bytes b0 b1 hlen hjoin

theorem codec.Cursor.read_string32.reads (bytes : Slice U8) (b0 b1 b2 b3 : U8)
    (hlen : bytes.length ≤ 4294967295)
    (hjoin : (BitVec.fromBEBytes [b0.bv, b1.bv, b2.bv, b3.bv]).cast (by simp) = (UScalar.cast .U32 (Slice.len bytes)).bv) :
    ∀ (c : codec.Cursor) (tail : List U8), c.Starts (([b0, b1, b2, b3] ++ bytes.val) ++ tail) →
      codec.Cursor.read_string32 c ⦃ r c' =>
        (∃ v, r = .Ok v ∧ v.val = bytes.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄ := by
  intro c tail ⟨hp, hd⟩
  unfold codec.Cursor.read_string32
  refine WP.spec_bind (codec.Cursor.read_u32.spec c) ?_
  rintro ⟨r, c1⟩ ⟨hbytes, hpost⟩
  have hlt : c.pos.val + 4 ≤ c.bytes.length := by
    have : (c.bytes.val.drop c.pos.val).length = (([b0, b1, b2, b3] ++ bytes.val) ++ tail).length :=
      congrArg List.length hd
    simp [Slice.length] at this ⊢; omega
  cases r with
  | Err e => simp [codec.Cursor.ShortRead, Slice.length] at hpost hlt; omega
  | Ok len32 =>
    simp only [hlt, true_and] at hpost
    have h0 : c.pos.val < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h1 : c.pos.val + 1 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h2 : c.pos.val + 2 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have h3 : c.pos.val + 3 < c.bytes.val.length := by simp [Slice.length] at hlt; omega
    have hd0 := List.drop_eq_getElem_cons h0; rw [hd] at hd0; injection hd0 with eq0 hd1'
    have hd1 := List.drop_eq_getElem_cons h1; rw [← hd1'] at hd1; injection hd1 with eq1 hd2'
    have hd2 := List.drop_eq_getElem_cons h2; rw [← hd2'] at hd2; injection hd2 with eq2 hd3'
    have hd3 := List.drop_eq_getElem_cons h3; rw [← hd3'] at hd3; injection hd3 with eq3 hrest
    have hbv : len32.bv = (UScalar.cast .U32 (Slice.len bytes)).bv := by
      rw [hpost.2, hd, ← hd1', ← hd2', ← hd3', ← hjoin]
      rfl
    have hval : (UScalar.cast .Usize len32).val = bytes.length := by
      have hlen32 : len32.val = bytes.length := by
        have hcast : (UScalar.cast .U32 (Slice.len bytes)).val = bytes.length := by
          simp only [UScalar.cast_val_eq, UScalarTy.numBits, Slice.len_val, Slice.length]
          simp only [Slice.length] at hlen
          exact Nat.mod_eq_of_lt (by omega)
        have heq : len32 = UScalar.cast .U32 (Slice.len bytes) := by
          simp [UScalar.eq_equiv_bv_eq, hbv]
        rw [heq, hcast]
      simp [hlen32]
    have hcast_eq : UScalar.cast .Usize len32 = Slice.len bytes := by
      apply UScalar.eq_of_val_eq
      simp [hval]
    have hc1 : c1.Starts (bytes.val ++ tail) := by
      refine ⟨?_, ?_⟩
      · simp only [hbytes, hpost.1, Slice.length] at hlt ⊢; omega
      · rw [hbytes, hpost.1]; simpa using hrest.symm
    step
    rw [c', hcast_eq]
    simpa [hbytes] using read_bytes_reads bytes c1 tail hc1

theorem write_string32_roundtrip (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 4 + bytes.length ≤ Usize.max) :
    codec.write_string32 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => ∃ bs, out'.val = out.val ++ bs ∧
          ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bs ++ tail) →
            codec.Cursor.read_string32 c ⦃ r' c' =>
              (∃ v, r' = .Ok v ∧ v.val = bytes.val) ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄
      | .Err _ => out' = out ∧ 4294967295 < bytes.length ⦄ := by
  apply WP.spec_mono (codec.write_string32.spec out bytes h)
  intro ⟨r, out'⟩ hpost
  cases r with
  | Err e => exact hpost
  | Ok u =>
    rcases hpost with ⟨hlen, hval, _⟩
    obtain ⟨b0, b1, b2, b3, hbs, hjoin⟩ := be32_roundtrip (UScalar.cast .U32 (Slice.len bytes))
    refine ⟨[b0, b1, b2, b3] ++ bytes.val, by rw [hval, ← hbs, List.append_assoc], ?_⟩
    exact codec.Cursor.read_string32.reads bytes b0 b1 b2 b3 hlen hjoin

/-! ## Closed enums and opcode tags in `types.rs` -/

@[step]
theorem types.TextobjectKind.from_wire.spec (raw : U8) :
    types.TextobjectKind.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.TextobjectKind.from_wire
  split <;> simp

@[step]
theorem types.TextobjectKind.to_wire.spec (self : types.TextobjectKind) :
    types.TextobjectKind.to_wire self ⦃ _ => True ⦄ := by
  unfold types.TextobjectKind.to_wire
  cases self <;> simp

theorem types.TextobjectKind.roundtrip (k : types.TextobjectKind) :
    ∃ b, types.TextobjectKind.to_wire k = ok b ∧ types.TextobjectKind.from_wire b = ok (some k) := by
  cases k <;> simp [types.TextobjectKind.to_wire, types.TextobjectKind.from_wire, global_simps] <;>
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)

@[step]
theorem types.TextobjectDirection.from_wire.spec (raw : U8) :
    types.TextobjectDirection.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.TextobjectDirection.from_wire
  split <;> simp

@[step]
theorem types.TextobjectDirection.to_wire.spec (self : types.TextobjectDirection) :
    types.TextobjectDirection.to_wire self ⦃ _ => True ⦄ := by
  unfold types.TextobjectDirection.to_wire
  cases self <;> simp

theorem types.TextobjectDirection.roundtrip (d : types.TextobjectDirection) :
    ∃ b, types.TextobjectDirection.to_wire d = ok b ∧ types.TextobjectDirection.from_wire b = ok (some d) := by
  cases d <;> simp [types.TextobjectDirection.to_wire, types.TextobjectDirection.from_wire, global_simps] <;>
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)

set_option linter.unreachableTactic false in
parser_protocol legacy {

@[step]
theorem types.StructuralNavAction.from_wire.spec (raw : U8) :
    types.StructuralNavAction.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.StructuralNavAction.from_wire
  have hbase : types.STRUCTURAL_NAV_ANCESTOR_BASE.val = 16 := by simp [global_simps]
  have h0 : (0#8#uscalar : U8).val = 0 := rfl
  have h1 : (1#8#uscalar : U8).val = 1 := rfl
  have h2 : (2#8#uscalar : U8).val = 2 := rfl
  have h3 : (3#8#uscalar : U8).val = 3 := rfl
  split
  · simp
  · simp
  · simp
  · simp
  · step*

@[step]
theorem types.StructuralNavAction.to_wire.spec (self : types.StructuralNavAction) :
    types.StructuralNavAction.to_wire self ⦃ _ => True ⦄ := by
  unfold types.StructuralNavAction.to_wire
  have hbase : types.STRUCTURAL_NAV_ANCESTOR_BASE.val = 16 := by simp [global_simps]
  have hrmax : U8.rMax = 255 := rfl
  cases self with
  | Ancestor depth =>
    step*
  | _ => simp

theorem types.StructuralNavAction.from_wire_reserved (raw : U8) (hlo : 4 ≤ raw.val) (hhi : raw.val ≤ 15) :
    types.StructuralNavAction.from_wire raw = ok none := by
  unfold types.StructuralNavAction.from_wire
  have h4 : 4#u8 ≤ raw := by scalar_tac
  have h15 : raw ≤ 15#u8 := by scalar_tac
  have h0 : (0#8#uscalar : U8).val = 0 := rfl
  have h1 : (1#8#uscalar : U8).val = 1 := rfl
  have h2 : (2#8#uscalar : U8).val = 2 := rfl
  have h3 : (3#8#uscalar : U8).val = 3 := rfl
  split
  · omega
  · omega
  · omega
  · omega
  · simp [h4, h15]

theorem types.StructuralNavAction.roundtrip (a : types.StructuralNavAction)
    (hdepth : match a with | .Ancestor d => d.val ≤ 239 | _ => True) :
    ∃ b, types.StructuralNavAction.to_wire a = ok b ∧ types.StructuralNavAction.from_wire b = ok (some a) := by
  cases a with
  | Parent =>
    refine ⟨0#u8, rfl, ?_⟩
    unfold types.StructuralNavAction.from_wire
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)
  | FirstChild =>
    refine ⟨1#u8, rfl, ?_⟩
    unfold types.StructuralNavAction.from_wire
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)
  | NextSibling =>
    refine ⟨2#u8, rfl, ?_⟩
    unfold types.StructuralNavAction.from_wire
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)
  | PrevSibling =>
    refine ⟨3#u8, rfl, ?_⟩
    unfold types.StructuralNavAction.from_wire
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)
  | Ancestor d =>
    simp only at hdepth
    unfold types.StructuralNavAction.to_wire
    have hbase : types.STRUCTURAL_NAV_ANCESTOR_BASE = 16#u8 := by simp [global_simps]
    have hsub : core.num.U8.MAX - types.STRUCTURAL_NAV_ANCESTOR_BASE = ok 239#u8 := by
      simp only [hbase]; rfl
    have hspec : types.STRUCTURAL_NAV_ANCESTOR_BASE + d ⦃ b => b.val = 16 + d.val ⦄ := by
      step*
    obtain ⟨b, hb_eq, hbval⟩ : ∃ b, types.STRUCTURAL_NAV_ANCESTOR_BASE + d = ok b ∧ b.val = 16 + d.val := by
      rcases hm : (types.STRUCTURAL_NAV_ANCESTOR_BASE + d).match with v | _ | _
      · rw [Result.match.isOk] at hm
        exact ⟨v, hm, (WP.spec_ok v).mp (hm ▸ hspec)⟩
      · rw [Result.match.isDiv] at hm; exact (WP.spec_div.mp (hm ▸ hspec)).elim
      · rw [Result.match.isVis] at hm; exact ((WP.spec_vis _ _).mp (hm ▸ hspec)).elim
    refine ⟨b, ?_, ?_⟩
    · have hnot : ¬ (239 < d.val) := by omega
      simp [hsub, hb_eq, hnot]
    · unfold types.StructuralNavAction.from_wire
      have h4 : 4#u8 ≤ b := by scalar_tac
      have hn15 : ¬ (b ≤ 15#u8) := by scalar_tac
      have h0 : (0#8#uscalar : U8).val = 0 := rfl
      have h1 : (1#8#uscalar : U8).val = 1 := rfl
      have h2 : (2#8#uscalar : U8).val = 2 := rfl
      have h3 : (3#8#uscalar : U8).val = 3 := rfl
      have hsub_spec : b - types.STRUCTURAL_NAV_ANCESTOR_BASE ⦃ r => r = d ⦄ := by
        step*
      have hsubb : b - types.STRUCTURAL_NAV_ANCESTOR_BASE = ok d := by
        rcases hm : (b - types.STRUCTURAL_NAV_ANCESTOR_BASE).match with v | _ | _
        · rw [Result.match.isOk] at hm
          have hpost := (WP.spec_ok v).mp (hm ▸ hsub_spec)
          rw [hm, hpost]
        · rw [Result.match.isDiv] at hm; exact (WP.spec_div.mp (hm ▸ hsub_spec)).elim
        · rw [Result.match.isVis] at hm; exact ((WP.spec_vis _ _).mp (hm ▸ hsub_spec)).elim
      split
      · omega
      · omega
      · omega
      · omega
      · simp [h4, hn15, hsubb]
}

set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

@[step]
theorem types.StructuralNavAction.from_wire.spec (raw : U8) :
    types.StructuralNavAction.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.StructuralNavAction.from_wire
  split <;> simp

@[step]
theorem types.StructuralNavAction.to_wire.spec (self : types.StructuralNavAction) :
    types.StructuralNavAction.to_wire self ⦃ _ => True ⦄ := by
  unfold types.StructuralNavAction.to_wire
  cases self <;> simp

theorem types.StructuralNavAction.from_wire_reserved (raw : U8) (hlo : 4 ≤ raw.val) :
    types.StructuralNavAction.from_wire raw = ok none := by
  unfold types.StructuralNavAction.from_wire
  have h0 : (0#8#uscalar : U8).val = 0 := rfl
  have h1 : (1#8#uscalar : U8).val = 1 := rfl
  have h2 : (2#8#uscalar : U8).val = 2 := rfl
  have h3 : (3#8#uscalar : U8).val = 3 := rfl
  split <;> first | rfl | omega

theorem types.StructuralNavAction.roundtrip (a : types.StructuralNavAction) :
    let b : U8 := match a with
      | .Parent => 0#u8
      | .FirstChild => 1#u8
      | .NextSibling => 2#u8
      | .PrevSibling => 3#u8
    types.StructuralNavAction.to_wire a = ok b ∧ types.StructuralNavAction.from_wire b = ok (some a) := by
  cases a <;> constructor <;> rfl

theorem types.ParserCommand.ancestor_chain_opcode (req : types.RequestAncestorChain) :
    types.ParserCommand.opcode (.RequestAncestorChain req) = ok 0x47#u8 := by
  simp [types.ParserCommand.opcode, global_simps]

theorem types.ParserEvent.ancestor_chain_opcode (ev : types.AncestorChainResult) :
    types.ParserEvent.opcode (.AncestorChainResult ev) = ok 0x48#u8 := by
  simp [types.ParserEvent.opcode, global_simps]

}

theorem types.ParserCommand.structural_nav_opcode (req : types.RequestStructuralNav) :
    types.ParserCommand.opcode (.RequestStructuralNav req) = ok 0x2F#u8 := by
  simp [types.ParserCommand.opcode, global_simps]

theorem types.ParserEvent.node_info_opcode (ev : types.NodeInfo) :
    types.ParserEvent.opcode (.NodeInfo ev) = ok 0x3D#u8 := by
  simp [types.ParserEvent.opcode, global_simps]

@[step]
theorem types.SymbolKind.from_wire.spec (raw : U8) :
    types.SymbolKind.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.SymbolKind.from_wire
  split <;> simp

@[step]
theorem types.SymbolKind.to_wire.spec (self : types.SymbolKind) :
    types.SymbolKind.to_wire self ⦃ _ => True ⦄ := by
  unfold types.SymbolKind.to_wire
  cases self <;> simp

theorem types.SymbolKind.roundtrip (k : types.SymbolKind) :
    ∃ b, types.SymbolKind.to_wire k = ok b ∧ types.SymbolKind.from_wire b = ok (some k) := by
  cases k <;> simp [types.SymbolKind.to_wire, types.SymbolKind.from_wire, global_simps] <;>
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)

@[step]
theorem types.BudgetSubject.from_wire.spec (raw : U8) :
    types.BudgetSubject.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.BudgetSubject.from_wire
  split <;> simp

@[step]
theorem types.BudgetSubject.to_wire.spec (self : types.BudgetSubject) :
    types.BudgetSubject.to_wire self ⦃ _ => True ⦄ := by
  unfold types.BudgetSubject.to_wire
  cases self <;> simp

theorem types.BudgetSubject.roundtrip (s : types.BudgetSubject) :
    ∃ b, types.BudgetSubject.to_wire s = ok b ∧ types.BudgetSubject.from_wire b = ok (some s) := by
  cases s <;> simp [types.BudgetSubject.to_wire, types.BudgetSubject.from_wire, global_simps] <;>
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)

@[step]
theorem types.LogLevel.from_wire.spec (raw : U8) :
    types.LogLevel.from_wire raw ⦃ _ => True ⦄ := by
  unfold types.LogLevel.from_wire
  split <;> simp

@[step]
theorem types.LogLevel.to_wire.spec (self : types.LogLevel) :
    types.LogLevel.to_wire self ⦃ _ => True ⦄ := by
  unfold types.LogLevel.to_wire
  cases self <;> simp

theorem types.LogLevel.roundtrip (l : types.LogLevel) :
    ∃ b, types.LogLevel.to_wire l = ok b ∧ types.LogLevel.from_wire b = ok (some l) := by
  cases l <;> simp [types.LogLevel.to_wire, types.LogLevel.from_wire, global_simps] <;>
    split <;> first | rfl | (exfalso; exact absurd rfl (by assumption)) | (exfalso; revert ‹_›; decide)

@[step]
theorem types.ParserCommand.opcode.spec (self : types.ParserCommand) :
    types.ParserCommand.opcode self ⦃ _ => True ⦄ := by
  unfold types.ParserCommand.opcode
  cases self <;> simp

@[step]
theorem types.ParserEvent.opcode.spec (self : types.ParserEvent) :
    types.ParserEvent.opcode self ⦃ _ => True ⦄ := by
  unfold types.ParserEvent.opcode
  cases self <;> simp

end minga_parser_core
