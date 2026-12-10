module
public import MingaProofs.WireDecode
public import MingaProofs.WireWriters
public meta import MingaProofs.Total
public meta import Lean
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unreachableTactic false

/-! # Decoding what an encoder wrote gives the value back

For each generated encoder `encode_x` that has a decoder `decode_x`, `encode_x.wrote` says: if the encoder returns `Ok`, then the bytes it appended, wherever they sit in a slice and whatever follows them, are read by `decode_x` as the value the encoder was given, and the decoder stops just past them.

The theorems are built from the bottom. The integer, string and count writers are proved against their readers by hand. Each closed enum's `to_wire` is proved against its reader by cases. Every counted array is shown to be one general array writer and reader, which are proved once. A structure's encoder is then stepped through, collecting what each writer it calls wrote, and its decoder is run over those bytes one reader at a time; `prove_round_trips` does that for every encoder, callee first, and fails naming any pair it cannot prove; its list of exceptions is empty. The three sectioned messages, whose encoders overwrite bytes they wrote earlier, are proved at the end of the file by `prove_sectioned_round_trips`.

A message with a field that is written only when an earlier field says so does not round-trip for every value: the decoder gives the unwritten field its default. Its theorem is for the values the decoder can return, `Produced decode_x value`, and so is the theorem of anything that holds one.

An encoder's theorem is about the runs that return: in the model a vector cannot grow past `usize::MAX` bytes, where Rust would abort on allocation failure, so an encoder that runs out of room has no result to speak about. `WireWriters.lean` proves the byte writers do return while their bytes fit. -/

namespace minga_wire

/-- The bytes from the cursor to the end of its slice are `l`. -/
def codec.Cursor.Starts (c : codec.Cursor) (l : List U8) : Prop :=
  c.pos.val ≤ c.bytes.length ∧ c.bytes.val.drop c.pos.val = l

/-- `dec` reads the bytes `bs` back as `v`: wherever `bs` sits in a slice, with anything after it, `dec` at its first byte returns `Ok v` and stops just past its last byte. -/
def Reads {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (v : T) (bs : List U8) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bs ++ tail) →
    ∃ c', dec c = ok (.Ok v, c') ∧ c'.bytes = c.bytes ∧ c'.Starts tail

/-- `out'` is `out` with some bytes appended, and `P` holds of those bytes. -/
def Wrote (out out' : alloc.vec.Vec U8) (P : List U8 → Prop) : Prop :=
  ∃ bs, out'.val = out.val ++ bs ∧ P bs

/-- Partial correctness: if `m` returns `y`, then `P y`. An encoder can fail in the model only by growing its buffer past `usize::MAX` bytes, so its theorems are stated for the runs that return. -/
def Returns {α : Type} (m : Result α) (P : α → Prop) : Prop := ∀ y, m = ok y → P y

/-- A computation that meets a specification returns a value that satisfies it. -/
theorem spec_eq_ok {α : Type} {m : Result α} {P : α → Prop} (h : m ⦃ P ⦄) : ∃ y, m = ok y ∧ P y := by
  rcases hm : m.match with a | _ | ⟨e, kk⟩
  · rw [Result.match.isOk] at hm
    subst hm
    exact ⟨a, rfl, (WP.spec_ok a).mp h⟩
  · rw [Result.match.isDiv] at hm
    subst hm
    exact (WP.spec_div.mp h).elim
  · rw [Result.match.isVis] at hm
    subst hm
    exact ((WP.spec_vis _ _).mp h).elim

theorem bind_ok_inv {α β : Type} {m : Result α} {k : α → Result β} {y : β} (h : (m >>= k) = ok y) :
    ∃ x, m = ok x ∧ k x = ok y := by
  rcases hm : m.match with a | _ | ⟨e, kk⟩
  · rw [Result.match.isOk] at hm
    subst hm
    exact ⟨a, rfl, by simpa using h⟩
  · rw [Result.match.isDiv] at hm
    subst hm
    simp at h
  · rw [Result.match.isVis] at hm
    subst hm
    simp at h

theorem Returns.bind {α β : Type} {m : Result α} {k : α → Result β} {P : α → Prop} {Q : β → Prop}
    (hm : Returns m P) (hk : ∀ x, P x → Returns (k x) Q) : Returns (m >>= k) Q := by
  intro y h
  obtain ⟨x, hx, hy⟩ := bind_ok_inv h
  exact hk x (hm x hx) y hy

theorem Returns.ok {α : Type} {x : α} {P : α → Prop} (h : P x) : Returns (ok x) P := by
  intro y hy
  rw [Result.ok.injEq] at hy
  exact hy ▸ h

theorem Returns.of_spec {α : Type} {m : Result α} {P : α → Prop} (h : m ⦃ P ⦄) : Returns m P := by
  intro y hy
  subst hy
  exact (WP.spec_ok y).mp h

theorem List.drop_eq_cons {α : Type} [Inhabited α] {l : List α} {n : Nat} {a : α} {t : List α} (h : l.drop n = a :: t) :
    n < l.length ∧ l[n]! = a ∧ l.drop (n + 1) = t := by
  have hn : n < l.length := by
    by_contra hc
    rw [List.drop_eq_nil_of_le (by omega)] at h
    cases h
  have hd := List.drop_eq_getElem_cons hn
  rw [h] at hd
  injection hd with h1 h2
  exact ⟨hn, by simp [getElem!_pos, hn, h1], h2.symm⟩

theorem codec.Cursor.read_u8.reads (b : U8) : Reads codec.Cursor.read_u8 b [b] := by
  intro c tail ⟨hp, hd⟩
  obtain ⟨hn, hb, ht⟩ := List.drop_eq_cons hd
  obtain ⟨⟨r, c'⟩, hm, hbytes, hpost⟩ := spec_eq_ok (codec.Cursor.read_u8.spec c)
  rw [hm]
  cases r with
  | Ok b' =>
    simp at hpost
    refine ⟨c', ?_, hbytes, ?_⟩
    · simp [hpost.2.1, ← hb]
    · constructor
      · simp [hbytes]; scalar_tac
      · rw [hbytes, hpost.2.2]; exact ht
  | Err e =>
    simp at hpost
    scalar_tac

theorem alloc.vec.Vec.push.wrote (out : alloc.vec.Vec U8) (b : U8) :
    Returns (alloc.vec.Vec.push out b) (fun out' => Wrote out out' (Reads codec.Cursor.read_u8 b)) := by
  intro out' h
  refine ⟨[b], ?_, codec.Cursor.read_u8.reads b⟩
  unfold alloc.vec.Vec.push at h
  simp only at h
  split at h
  · rw [Result.ok.injEq] at h
    subst h
    simp
  · simp at h

theorem Reads.of_spec {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {v : T} {bs : List U8}
    (h : ∀ (c : codec.Cursor) (tail : List U8), c.Starts (bs ++ tail) →
      dec c ⦃ r c' => r = .Ok v ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄) : Reads dec v bs := by
  intro c tail hc
  obtain ⟨⟨r, c'⟩, he, hr, hb, hs⟩ := spec_eq_ok (h c tail hc)
  subst hr
  exact ⟨c', he, hb, hs⟩

theorem Reads.spec {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {v : T} {bs : List U8} (h : Reads dec v bs) (c : codec.Cursor) (tail : List U8) (hc : c.Starts (bs ++ tail)) :
    dec c ⦃ r c' => r = .Ok v ∧ c'.bytes = c.bytes ∧ c'.Starts tail ⦄ := by
  obtain ⟨c', he, hb, hs⟩ := h c tail hc
  rw [he]
  simp [hb, hs]

/-- What `Starts` says about the first byte. -/
theorem codec.Cursor.Starts.head {c : codec.Cursor} {a : U8} {t : List U8} (h : c.Starts (a :: t)) :
    c.pos.val < c.bytes.length ∧ c.bytes.val[c.pos.val]! = a ∧ c.bytes.val.drop (c.pos.val + 1) = t :=
  List.drop_eq_cons h.2

/-- Splitting a `u16` into its two big-endian bytes and joining them gives it back. Proved bit by bit, not with `bv_decide`. -/
theorem be16_join (v : BitVec 16) :
    ((v >>> 8).setWidth 8).setWidth 16 <<< 8 ||| (v.setWidth 8).setWidth 16 = v := by
  ext i hi
  simp [BitVec.getElem_or, BitVec.getElem_shiftLeft, BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
  interval_cases i <;> simp [BitVec.getLsbD_eq_getElem]

theorem codec.Cursor.read_u16.reads (v : U16) (hi lo : U8) (hhi : hi.bv = (v.bv >>> 8).setWidth 8)
    (hlo : lo.bv = v.bv.setWidth 8) : Reads codec.Cursor.read_u16 v [hi, lo] := by
  apply Reads.of_spec
  intro c tail hc
  obtain ⟨h0, h1, h2⟩ := hc.head
  obtain ⟨h3, h4, h5⟩ := List.drop_eq_cons h2
  unfold codec.Cursor.read_u16
  step*
  have hb : b = hi := by simp_all
  have hb1 : b1 = lo := by simp_all
  refine ⟨?_, by simp_all, by simp_all, by simp_all⟩
  congr 1
  simp only [UScalar.eq_equiv_bv_eq, i3_post1, i1_post1, i_post, i2_post, UScalar.cast_bv_eq, UScalarTy.numBits, hb,
    hb1, hhi, hlo]
  exact be16_join v.bv

/-- What a computation returned satisfies its specification. -/
theorem ok_post {α : Type} {m : Result α} {x : α} {P : α → Prop} (h : m = ok x) (hs : m ⦃ P ⦄) : P x := by
  subst h
  exact (WP.spec_ok x).mp hs

theorem alloc.vec.Vec.push_ok {out out' : alloc.vec.Vec U8} {b : U8} (h : alloc.vec.Vec.push out b = ok out') :
    out'.val = out.val ++ [b] := by
  unfold alloc.vec.Vec.push at h
  simp only at h
  split at h
  · rw [Result.ok.injEq] at h
    subst h
    simp
  · simp at h

theorem lift_ok {α : Type} {x y : α} (h : lift x = ok y) : y = x := by
  unfold lift at h
  rw [Result.ok.injEq] at h
  exact h.symm

theorem codec.write_u16.wrote (out : alloc.vec.Vec U8) (v : U16) :
    Returns (codec.write_u16 out v) (fun out' => Wrote out out' (Reads codec.Cursor.read_u16 v)) := by
  unfold codec.write_u16
  intro out' h
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨i1, hi1, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  obtain ⟨i2, hi2, h⟩ := bind_ok_inv h
  have hs := ok_post hi (U16.ShiftRight_IScalar_spec v 8#i32 (by decide) (by decide))
  have e1 := alloc.vec.Vec.push_ok ho1
  have e2 := alloc.vec.Vec.push_ok h
  refine ⟨[i1, i2], by simp [e1, e2], codec.Cursor.read_u16.reads v i1 i2 ?_ ?_⟩
  · rw [lift_ok hi1]; simp [hs.2]
  · rw [lift_ok hi2]; simp

/-- Splitting a `u32` into its four big-endian bytes and joining them gives it back. -/
theorem be32_join (v : BitVec 32) :
    ((v >>> 24).setWidth 8).setWidth 32 <<< 24 ||| ((v >>> 16).setWidth 8).setWidth 32 <<< 16 |||
      ((v >>> 8).setWidth 8).setWidth 32 <<< 8 ||| (v.setWidth 8).setWidth 32 = v := by
  ext i hi
  simp [BitVec.getElem_or, BitVec.getElem_shiftLeft, BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
  interval_cases i <;> simp [BitVec.getLsbD_eq_getElem]

theorem codec.Cursor.read_u32.reads (v : U32) (x0 x1 x2 x3 : U8) (h0 : x0.bv = (v.bv >>> 24).setWidth 8)
    (h1 : x1.bv = (v.bv >>> 16).setWidth 8) (h2 : x2.bv = (v.bv >>> 8).setWidth 8) (h3 : x3.bv = v.bv.setWidth 8) :
    Reads codec.Cursor.read_u32 v [x0, x1, x2, x3] := by
  apply Reads.of_spec
  intro c tail hc
  obtain ⟨p0, e0, d0⟩ := hc.head
  obtain ⟨p1, e1, d1⟩ := List.drop_eq_cons d0
  obtain ⟨p2, e2, d2⟩ := List.drop_eq_cons d1
  obtain ⟨p3, e3, d3⟩ := List.drop_eq_cons d2
  unfold codec.Cursor.read_u32
  step*
  have hb : b = x0 := by simp_all
  have hb1 : b1 = x1 := by simp_all
  have hb2 : b2 = x2 := by simp_all
  have hb3 : b3 = x3 := by simp_all
  refine ⟨?_, by simp_all, by simp_all, by simp_all⟩
  congr 1
  simp only [UScalar.eq_equiv_bv_eq, i9_post1, i7_post1, i4_post1, i1_post1, i3_post1, i6_post1, i_post, i2_post,
    i5_post, i8_post, UScalar.cast_bv_eq, UScalarTy.numBits, hb, hb1, hb2, hb3, h0, h1, h2, h3]
  exact be32_join v.bv

theorem codec.write_u32.wrote (out : alloc.vec.Vec U8) (v : U32) :
    Returns (codec.write_u32 out v) (fun out' => Wrote out out' (Reads codec.Cursor.read_u32 v)) := by
  unfold codec.write_u32
  intro out' h
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨i1, hi1, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  obtain ⟨i2, hi2, h⟩ := bind_ok_inv h
  obtain ⟨i3, hi3, h⟩ := bind_ok_inv h
  obtain ⟨out2, ho2, h⟩ := bind_ok_inv h
  obtain ⟨i4, hi4, h⟩ := bind_ok_inv h
  obtain ⟨i5, hi5, h⟩ := bind_ok_inv h
  obtain ⟨out3, ho3, h⟩ := bind_ok_inv h
  obtain ⟨i6, hi6, h⟩ := bind_ok_inv h
  have s1 := ok_post hi (U32.ShiftRight_IScalar_spec v 24#i32 (by decide) (by decide))
  have s2 := ok_post hi2 (U32.ShiftRight_IScalar_spec v 16#i32 (by decide) (by decide))
  have s3 := ok_post hi4 (U32.ShiftRight_IScalar_spec v 8#i32 (by decide) (by decide))
  have e1 := alloc.vec.Vec.push_ok ho1
  have e2 := alloc.vec.Vec.push_ok ho2
  have e3 := alloc.vec.Vec.push_ok ho3
  have e4 := alloc.vec.Vec.push_ok h
  refine ⟨[i1, i3, i5, i6], by simp [e1, e2, e3, e4], codec.Cursor.read_u32.reads v i1 i3 i5 i6 ?_ ?_ ?_ ?_⟩
  · rw [lift_ok hi1]; simp [s1.2]
  · rw [lift_ok hi3]; simp [s2.2]
  · rw [lift_ok hi5]; simp [s3.2]
  · rw [lift_ok hi6]; simp

/-- A `u32` below 2^24 splits into three big-endian bytes that join back to it. -/
theorem be24_join (v : BitVec 32) (hv : v.toNat ≤ 16777215) :
    ((v >>> 16).setWidth 8).setWidth 32 <<< 16 ||| ((v >>> 8).setWidth 8).setWidth 32 <<< 8 |||
      (v.setWidth 8).setWidth 32 = v := by
  have h := be32_join v
  have h0 : ((v >>> 24).setWidth 8).setWidth 32 <<< 24 = 0#32 := by
    apply BitVec.eq_of_toNat_eq
    simp [BitVec.toNat_ushiftRight, Nat.shiftRight_eq_div_pow]
    omega
  rw [h0] at h
  simpa using h

theorem codec.Cursor.read_u24.reads (v : U32) (x0 x1 x2 : U8) (hv : v.val ≤ 16777215)
    (h0 : x0.bv = (v.bv >>> 16).setWidth 8) (h1 : x1.bv = (v.bv >>> 8).setWidth 8) (h2 : x2.bv = v.bv.setWidth 8) :
    Reads codec.Cursor.read_u24 v [x0, x1, x2] := by
  apply Reads.of_spec
  intro c tail hc
  obtain ⟨p0, e0, d0⟩ := hc.head
  obtain ⟨p1, e1, d1⟩ := List.drop_eq_cons d0
  obtain ⟨p2, e2, d2⟩ := List.drop_eq_cons d1
  unfold codec.Cursor.read_u24
  step*
  have hb : b = x0 := by simp_all
  have hb1 : b1 = x1 := by simp_all
  have hb2 : b2 = x2 := by simp_all
  refine ⟨?_, by simp_all, by simp_all, by simp_all⟩
  congr 1
  simp only [UScalar.eq_equiv_bv_eq, i6_post1, i4_post1, i1_post1, i3_post1, i_post, i2_post, i5_post,
    UScalar.cast_bv_eq, UScalarTy.numBits, hb, hb1, hb2, h0, h1, h2]
  exact be24_join v.bv hv

theorem codec.write_u24.wrote (out : alloc.vec.Vec U8) (v : U32) :
    Returns (codec.write_u24 out v)
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads codec.Cursor.read_u24 v)) := by
  unfold codec.write_u24
  intro ⟨r, out'⟩ h hr
  split at h
  · rw [Result.ok.injEq] at h
    cases h
    cases hr
  rename_i hv
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨i1, hi1, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  obtain ⟨i2, hi2, h⟩ := bind_ok_inv h
  obtain ⟨i3, hi3, h⟩ := bind_ok_inv h
  obtain ⟨out2, ho2, h⟩ := bind_ok_inv h
  obtain ⟨i4, hi4, h⟩ := bind_ok_inv h
  obtain ⟨out3, ho3, h⟩ := bind_ok_inv h
  rw [Result.ok.injEq] at h
  cases h
  have s1 := ok_post hi (U32.ShiftRight_IScalar_spec v 16#i32 (by decide) (by decide))
  have s2 := ok_post hi2 (U32.ShiftRight_IScalar_spec v 8#i32 (by decide) (by decide))
  have e1 := alloc.vec.Vec.push_ok ho1
  have e2 := alloc.vec.Vec.push_ok ho2
  have e3 := alloc.vec.Vec.push_ok ho3
  refine ⟨[i1, i3, i4], by simp [e1, e2, e3], codec.Cursor.read_u24.reads v i1 i3 i4 (by scalar_tac) ?_ ?_ ?_⟩
  · rw [lift_ok hi1]; simp [s1.2]
  · rw [lift_ok hi3]; simp [s2.2]
  · rw [lift_ok hi4]; simp

/-- A loop that returns satisfies `Q` if each iteration keeps the invariant, shrinks the measure, and satisfies `Q` when it stops. -/
theorem Returns.loop {α β : Type} (measure : α → Nat) (inv : α → Prop) (Q : β → Prop)
    (body : α → Result (ControlFlow α β))
    (hbody : ∀ x, inv x → Returns (body x) (fun r =>
      match r with
      | .done y => Q y
      | .cont x' => inv x' ∧ measure x' < measure x)) :
    ∀ x, inv x → Returns (loop body x) Q := by
  intro x
  induction hn : measure x using Nat.strong_induction_on generalizing x with
  | _ n ih =>
    intro hx y hy
    unfold Aeneas.Std.loop at hy
    obtain ⟨r, hr, hy⟩ := bind_ok_inv hy
    have hb := hbody x hx r hr
    cases r with
    | cont x' =>
      simp only at hb hy
      exact ih (measure x') (hn ▸ hb.2) x' rfl hb.1 y hy
    | done z =>
      simp only at hb hy
      rw [Result.ok.injEq] at hy
      exact hy ▸ hb

theorem codec.write_bytes.wrote (out : alloc.vec.Vec U8) (bytes : Slice U8) :
    Returns (codec.write_bytes out bytes) (fun out' => out'.val = out.val ++ bytes.val) := by
  unfold codec.write_bytes codec.write_bytes_loop
  have key := Returns.loop (fun (p : alloc.vec.Vec U8 × Usize) => bytes.length - p.2.val)
    (fun p => p.2.val ≤ bytes.length ∧ p.1.val = out.val ++ bytes.val.take p.2.val)
    (fun out' => out'.val = out.val ++ bytes.val)
    (fun (out1, index1) => codec.write_bytes_loop.body bytes out1 index1)
  apply key
  · rintro ⟨o, i⟩ ⟨hi, ho⟩ r hr
    simp only at hr
    unfold codec.write_bytes_loop.body at hr
    simp only at hr
    split at hr
    · rename_i hlt
      obtain ⟨b, hb, hr⟩ := bind_ok_inv hr
      obtain ⟨o1, ho1, hr⟩ := bind_ok_inv hr
      obtain ⟨i1, hi1, hr⟩ := bind_ok_inv hr
      rw [Result.ok.injEq] at hr
      subst hr
      have e1 := alloc.vec.Vec.push_ok ho1
      have hb' := ok_post hb (Slice.index_usize_spec bytes i (by scalar_tac))
      have hi1' := ok_post hi1 (Usize.add_spec (by scalar_tac))
      simp only
      refine ⟨⟨by scalar_tac, ?_⟩, by scalar_tac⟩
      have hlt' : i.val < bytes.val.length := by scalar_tac
      simp only at ho
      rw [e1, ho, hi1', show (1#usize).val = 1 from rfl, List.take_add_one, List.getElem?_eq_getElem hlt']
      simp [hb']
    · rw [Result.ok.injEq] at hr
      subst hr
      simp only
      have : i.val = bytes.length := by scalar_tac
      rw [ho, this]
      simp
  · simp

/-- The copy loop of `read_bytes` copies the `len` bytes that start at `i`. -/
theorem codec.Cursor.read_bytes_loop.copies (s : Slice U8) (i len : Usize) (out : alloc.vec.Vec U8)
    (index : Usize) (hi : i.val + len.val ≤ s.length) (hidx : index.val ≤ len.val)
    (hout : out.val = (s.val.drop i.val).take index.val) :
    codec.Cursor.read_bytes_loop s i len out index ⦃ out' => out'.val = (s.val.drop i.val).take len.val ⦄ := by
  unfold codec.Cursor.read_bytes_loop
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec U8 × Usize) => len.val - p.2.val)
    (fun p => p.2.val ≤ len.val ∧ p.1.val = (s.val.drop i.val).take p.2.val)
  · rintro ⟨o, j⟩ ⟨hj, ho⟩
    unfold codec.Cursor.read_bytes_loop.body
    simp only at hj ho
    step*
    have hjl : j.val < len.val := by scalar_tac
    refine ⟨by omega, ?_, by omega⟩
    have hlt : j.val < (s.val.drop i.val).length := by simp; scalar_tac
    rw [out1_post, ho, index1_post, i2_post, List.take_add_one, List.getElem?_eq_getElem hlt]
    simp [List.getElem_drop, i1_post]
  · exact ⟨hidx, hout⟩

attribute [-step] codec.Cursor.read_bytes_loop.spec in
attribute [local step] codec.Cursor.read_bytes_loop.copies in
theorem codec.Cursor.read_bytes.reads (bs : List U8) (v : alloc.vec.Vec U8) (len : Usize) (hv : v.val = bs)
    (hlen : len.val = bs.length) : Reads (fun c => codec.Cursor.read_bytes c len) v bs := by
  apply Reads.of_spec
  intro c tail ⟨hp, hd⟩
  have hlen' : c.pos.val + len.val ≤ c.bytes.length := by
    have := congrArg List.length hd
    simp at this
    scalar_tac
  unfold codec.Cursor.read_bytes
  step*
  · simp [alloc.vec.Vec.with_capacity]
  · refine ⟨?_, ?_, ?_⟩
    · congr 1
      apply alloc.vec.Vec.ext
      rw [out1_post, hd, hlen, hv]
      simp
    · simp only [i1_post]
      exact hlen'
    · simp only [i1_post, hlen]
      rw [← List.drop_drop, hd]
      simp

/-- A computation that meets "returns exactly `x`" is `ok x`. -/
theorem eq_ok_of_spec {α : Type} {m : Result α} {x : α} (h : m ⦃ y => y = x ⦄) : m = ok x := by
  obtain ⟨y, hy, rfl⟩ := spec_eq_ok h
  exact hy

/-- Splitting a `u64` into its two big-endian halves and joining them gives it back. -/
theorem be64_join (v : BitVec 64) :
    ((v >>> 32).setWidth 32).setWidth 64 <<< 32 ||| (v.setWidth 32).setWidth 64 = v := by
  ext i hi
  simp only [BitVec.getElem_or, BitVec.getElem_shiftLeft, BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight,
    BitVec.getLsbD_setWidth]
  by_cases h : i < 32
  · simp [h, BitVec.getLsbD_eq_getElem, hi]
  · have : 32 + (i - 32) = i := by omega
    simp [h, this, BitVec.getLsbD_eq_getElem, hi]
    omega

theorem codec.Cursor.read_u64.reads (v : U64) (hi lo : U32) (bs1 bs2 : List U8)
    (h1 : Reads codec.Cursor.read_u32 hi bs1) (h2 : Reads codec.Cursor.read_u32 lo bs2)
    (hhi : hi.bv = (v.bv >>> 32).setWidth 32) (hlo : lo.bv = v.bv.setWidth 32) :
    Reads codec.Cursor.read_u64 v (bs1 ++ bs2) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := h1 c (bs2 ++ tail) (by simpa [List.append_assoc] using hc)
  obtain ⟨c2, e2, hb2, hs2⟩ := h2 c1 tail hs1
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  unfold codec.Cursor.read_u64
  simp [e1, e2]
  apply eq_ok_of_spec
  step*
  congr 2
  simp only [UScalar.eq_equiv_bv_eq, *, UScalar.cast_bv_eq, UScalarTy.numBits]
  exact be64_join v.bv

theorem codec.write_u64.wrote (out : alloc.vec.Vec U8) (v : U64) :
    Returns (codec.write_u64 out v) (fun out' => Wrote out out' (Reads codec.Cursor.read_u64 v)) := by
  unfold codec.write_u64
  intro out' h
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨i1, hi1, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  obtain ⟨i2, hi2, h⟩ := bind_ok_inv h
  have s1 := ok_post hi (U64.ShiftRight_IScalar_spec v 32#i32 (by decide) (by decide))
  obtain ⟨bs1, e1, r1⟩ := codec.write_u32.wrote out i1 out1 ho1
  obtain ⟨bs2, e2, r2⟩ := codec.write_u32.wrote out1 i2 out' h
  refine ⟨bs1 ++ bs2, by simp [e1, e2], codec.Cursor.read_u64.reads v i1 i2 bs1 bs2 r1 r2 ?_ ?_⟩
  · rw [lift_ok hi1]; simp [s1.2]
  · rw [lift_ok hi2]; simp

/-- A count that fits is written as the `u16` it is. -/
theorem codec.write_count_u16.wrote (out : alloc.vec.Vec U8) (len : Usize) :
    Returns (codec.write_count_u16 out len) (fun p => p.1 = .Ok () →
      ∃ n : U16, n.val = len.val ∧ Wrote out p.2 (Reads codec.Cursor.read_u16 n)) := by
  unfold codec.write_count_u16
  intro ⟨r, out'⟩ h hr
  split at h
  · rw [Result.ok.injEq] at h
    cases h
    cases hr
  rename_i hv
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  rw [Result.ok.injEq] at h
  cases h
  refine ⟨i, ?_, codec.write_u16.wrote out i _ ho1⟩
  rw [lift_ok hi]
  simp
  scalar_tac

theorem codec.Cursor.read_string16.reads (v : alloc.vec.Vec U8) (n : U16) (bs : List U8) (hn : n.val = v.length)
    (h : Reads codec.Cursor.read_u16 n bs) : Reads codec.Cursor.read_string16 v (bs ++ v.val) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := h c (v.val ++ tail) (by simpa [List.append_assoc] using hc)
  obtain ⟨c2, e2, hb2, hs2⟩ := codec.Cursor.read_bytes.reads v.val v (UScalar.cast .Usize n) rfl
    (by simp; scalar_tac) c1 tail hs1
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  unfold codec.Cursor.read_string16
  simp [e1, lift]
  exact e2

theorem codec.write_string16.wrote (out : alloc.vec.Vec U8) (v : alloc.vec.Vec U8) :
    Returns (codec.write_string16 out (alloc.vec.Vec.deref v))
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads codec.Cursor.read_string16 v)) := by
  unfold codec.write_string16
  intro ⟨r, out'⟩ h hr
  obtain ⟨⟨r1, out1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  split at h
  · obtain ⟨out2, h2, h⟩ := bind_ok_inv h
    rw [Result.ok.injEq] at h
    cases h
    obtain ⟨n, hn, bs, e1, r1⟩ := codec.write_count_u16.wrote out _ _ h1 rfl
    have e2 := codec.write_bytes.wrote out1 _ _ h2
    have hd : (alloc.vec.Vec.deref v).val = v.val := by simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]
    refine ⟨bs ++ v.val, by simp [e1, e2, hd], codec.Cursor.read_string16.reads v n bs ?_ r1⟩
    rw [hn]
    simp [Slice.len, hd, alloc.vec.Vec.length]
  · rw [Result.ok.injEq] at h
    cases h
    cases hr

/-- A count that fits is written as the `u8` it is. -/
theorem codec.write_count_u8.wrote (out : alloc.vec.Vec U8) (len : Usize) :
    Returns (codec.write_count_u8 out len) (fun p => p.1 = .Ok () →
      ∃ n : U8, n.val = len.val ∧ Wrote out p.2 (Reads codec.Cursor.read_u8 n)) := by
  unfold codec.write_count_u8
  intro ⟨r, out'⟩ h hr
  split at h
  · rw [Result.ok.injEq] at h
    cases h
    cases hr
  rename_i hv
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  rw [Result.ok.injEq] at h
  cases h
  refine ⟨i, ?_, alloc.vec.Vec.push.wrote out i _ ho1⟩
  rw [lift_ok hi]
  simp
  scalar_tac

/-- A count that fits is written as the `u32` it is. -/
theorem codec.write_count_u32.wrote (out : alloc.vec.Vec U8) (len : Usize) :
    Returns (codec.write_count_u32 out len) (fun p => p.1 = .Ok () →
      ∃ n : U32, n.val = len.val ∧ Wrote out p.2 (Reads codec.Cursor.read_u32 n)) := by
  unfold codec.write_count_u32
  intro ⟨r, out'⟩ h hr
  split at h
  · rw [Result.ok.injEq] at h
    cases h
    cases hr
  rename_i hv
  obtain ⟨i, hi, h⟩ := bind_ok_inv h
  obtain ⟨out1, ho1, h⟩ := bind_ok_inv h
  rw [Result.ok.injEq] at h
  cases h
  refine ⟨i, ?_, codec.write_u32.wrote out i _ ho1⟩
  rw [lift_ok hi]
  simp
  scalar_tac

theorem codec.Cursor.read_string8.reads (v : alloc.vec.Vec U8) (n : U8) (bs : List U8) (hn : n.val = v.length)
    (h : Reads codec.Cursor.read_u8 n bs) : Reads codec.Cursor.read_string8 v (bs ++ v.val) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := h c (v.val ++ tail) (by simpa [List.append_assoc] using hc)
  obtain ⟨c2, e2, hb2, hs2⟩ := codec.Cursor.read_bytes.reads v.val v (UScalar.cast .Usize n) rfl
    (by simp; scalar_tac) c1 tail hs1
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  unfold codec.Cursor.read_string8
  simp [e1, lift]
  exact e2

theorem codec.write_string8.wrote (out : alloc.vec.Vec U8) (v : alloc.vec.Vec U8) :
    Returns (codec.write_string8 out (alloc.vec.Vec.deref v))
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads codec.Cursor.read_string8 v)) := by
  unfold codec.write_string8
  intro ⟨r, out'⟩ h hr
  obtain ⟨⟨r1, out1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  split at h
  · obtain ⟨out2, h2, h⟩ := bind_ok_inv h
    rw [Result.ok.injEq] at h
    cases h
    obtain ⟨n, hn, bs, e1, r1⟩ := codec.write_count_u8.wrote out _ _ h1 rfl
    have e2 := codec.write_bytes.wrote out1 _ _ h2
    have hd : (alloc.vec.Vec.deref v).val = v.val := by simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]
    refine ⟨bs ++ v.val, by simp [e1, e2, hd], codec.Cursor.read_string8.reads v n bs ?_ r1⟩
    rw [hn]
    simp [Slice.len, hd, alloc.vec.Vec.length]
  · rw [Result.ok.injEq] at h
    cases h
    cases hr

theorem codec.Cursor.read_string32.reads (v : alloc.vec.Vec U8) (n : U32) (bs : List U8) (hn : n.val = v.length)
    (h : Reads codec.Cursor.read_u32 n bs) : Reads codec.Cursor.read_string32 v (bs ++ v.val) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := h c (v.val ++ tail) (by simpa [List.append_assoc] using hc)
  obtain ⟨c2, e2, hb2, hs2⟩ := codec.Cursor.read_bytes.reads v.val v (UScalar.cast .Usize n) rfl
    (by simp; scalar_tac) c1 tail hs1
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  unfold codec.Cursor.read_string32
  simp [e1, lift]
  exact e2

theorem codec.write_string32.wrote (out : alloc.vec.Vec U8) (v : alloc.vec.Vec U8) :
    Returns (codec.write_string32 out (alloc.vec.Vec.deref v))
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads codec.Cursor.read_string32 v)) := by
  unfold codec.write_string32
  intro ⟨r, out'⟩ h hr
  obtain ⟨⟨r1, out1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  split at h
  · obtain ⟨out2, h2, h⟩ := bind_ok_inv h
    rw [Result.ok.injEq] at h
    cases h
    obtain ⟨n, hn, bs, e1, r1⟩ := codec.write_count_u32.wrote out _ _ h1 rfl
    have e2 := codec.write_bytes.wrote out1 _ _ h2
    have hd : (alloc.vec.Vec.deref v).val = v.val := by simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]
    refine ⟨bs ++ v.val, by simp [e1, e2, hd], codec.Cursor.read_string32.reads v n bs ?_ r1⟩
    rw [hn]
    simp [Slice.len, hd, alloc.vec.Vec.length]
  · rw [Result.ok.injEq] at h
    cases h
    cases hr

theorem Returns.mono {α : Type} {m : Result α} {P Q : α → Prop} (h : Returns m P) (hPQ : ∀ y, P y → Q y) :
    Returns m Q := fun y hy => hPQ y (h y hy)

/-- A decoder that is another decoder under a different name reads what that one reads. -/
theorem Reads.of_eq {T : Type} {dec dec' : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {v : T} {bs : List U8} (h : ∀ c, dec c = dec' c) (R : Reads dec' v bs) : Reads dec v bs := by
  intro c tail hc
  rw [h c]
  exact R c tail hc

theorem Wrote.intro {out out' : alloc.vec.Vec U8} {P : List U8 → Prop} (bs : List U8)
    (h1 : out'.val = out.val ++ bs) (h2 : P bs) : Wrote out out' P := ⟨bs, h1, h2⟩

/-- `v` is a value `dec` can return. A decoder that reads some fields only when an earlier field says so returns the others as their defaults, so only such values come back the same. -/
def Produced {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)) (v : T) : Prop :=
  ∃ c c', dec c = ok (core.result.Result.Ok v, c')

/-- Takes a run of a decoder that returned `Ok value` apart, down to each way it can return `Ok`, and replaces `value` by what that way returns. -/
syntax "inv_run " ident : tactic
macro_rules
  | `(tactic| inv_run $h) =>
    `(tactic| first
      | (obtain ⟨x, hx, $h⟩ := bind_ok_inv $h; (try rcases (x : _ × _) with ⟨_, _⟩); (try simp only [uncurry_apply_pair] at $h:ident);
         inv_run $h)
      | (split at $h:ident <;> inv_run $h)
      | (simp only [Result.ok.injEq, Prod.mk.injEq, reduceCtorEq, false_and, and_false] at $h:ident; done)
      | (simp only [Result.ok.injEq, Prod.mk.injEq, core.result.Result.Ok.injEq] at $h:ident; obtain ⟨hh, -⟩ := $h; subst hh))

open Lean Meta Elab Tactic in
/-- Closes `Returns (f args) ?P` with the round-trip lemma `f.wrote` of the writer `f`. -/
elab "wrote_lemma" : tactic => withMainContext do
  let goal ← getMainGoal
  let target ← instantiateMVars (← goal.getType)
  unless target.isAppOfArity ``minga_wire.Returns 3 do throwError "wrote_lemma: not a `Returns` goal"
  let m := target.appFn!.appArg!
  let .const f _ := m.getAppFn | throwError "wrote_lemma: no function at the head of {m}"
  let cands := [f ++ `wrote, `minga_wire ++ (f.replacePrefix `Aeneas.Std .anonymous) ++ `wrote]
  let env ← getEnv
  let some thm := cands.find? env.contains | throwError "wrote_lemma: no round-trip lemma for {f}"
  let id := mkIdent thm
  evalTactic (← `(tactic| first | exact $id | exact $id _ | exact $id _ _ | exact $id _ _ _ | exact $id _ _ _ _ | exact $id _ _ ⟨_, _, (by assumption)⟩))

open Lean Meta Elab Tactic in
/-- Succeeds when the encoder under `Returns` is of the given shape: a bind, a `match`, or a returned value. Unifying a `match` with a bind to find that out costs far more than looking. -/
elab "rt_shape " shape:ident : tactic => withMainContext do
  let target ← instantiateMVars (← (← getMainGoal).getType)
  unless target.isAppOfArity ``minga_wire.Returns 3 do throwError "rt_shape: not a `Returns` goal"
  let m := target.appFn!.appArg!.consumeMData
  let ok ← match shape.getId.eraseMacroScopes with
    | `bind => pure (m.isAppOf ``Bind.bind || m.isAppOf ``Aeneas.Std.bind)
    | `matcher => pure (← matchMatcherApp? m).isSome
    | `value => pure (m.isAppOf ``Aeneas.Std.Result.ok)
    | `binding => pure m.isLet
    | `ite => pure (m.isAppOf ``ite)
    | _ => throwError "rt_shape: unknown shape"
  unless ok do
    let inner := if m.isAppOf ``Aeneas.Std.bind || m.isAppOf ``Bind.bind then m.getAppArgs[m.getAppNumArgs - 2]!.getAppFn else m.getAppFn
    throwError "no round-trip lemma for {inner}"

/-- Steps through an encoder, collecting what each writer it calls wrote. -/
syntax "rt_enc" : tactic
macro_rules
  | `(tactic| rt_enc) =>
    `(tactic| first
      | (rt_shape bind; refine Returns.bind (by wrote_lemma) ?_; intro _ _; rt_enc)
      | (split_pairs; rt_enc)
      | (rt_shape matcher; split <;> rt_enc)
      | (rt_shape value; refine Returns.ok ?_; (first | (simp; done) | intro _))
      | (rt_shape binding; simp only []; rt_enc)
      | (rt_shape ite; split <;> (first | contradiction | rt_enc)))

open Lean Meta Elab Tactic in
/-- Finishes a round trip after `rt_enc`: joins the bytes the writers wrote, and reads them back through the decoder `dec`, one reader at a time. -/
elab "rt_dec " dec:ident : tactic => do
  -- Take apart what each writer wrote.
  let mut k := 0
  let mut again := true
  while again do
    again := false
    let goal ← getMainGoal
    for decl in ← goal.withContext getLCtx do
      if decl.isImplementationDetail then continue
      let ty := (← instantiateMVars decl.type).headBeta
      let isWrote (e : Expr) : Bool := e.headBeta.isAppOfArity ``minga_wire.Wrote 3
      let bs := mkIdent (Name.mkSimple s!"bs{k}")
      let e := mkIdent (Name.mkSimple s!"e{k}")
      let r := mkIdent (Name.mkSimple s!"R{k}")
      if isWrote ty then
        let fv := mkIdent (← goal.withContext (mkFreshUserName `w))
        goal.withContext do
          let g ← goal.rename decl.fvarId fv.getId
          replaceMainGoal [g]
        evalTactic (← `(tactic| obtain ⟨$bs, $e, $r⟩ := $fv))
        k := k + 1; again := true; break
      else if ty.isArrow && isWrote ty.bindingBody! then
        let fv := mkIdent (← goal.withContext (mkFreshUserName `w))
        goal.withContext do
          let g ← goal.rename decl.fvarId fv.getId
          replaceMainGoal [g]
        evalTactic (← `(tactic| (obtain ⟨$bs, $e, $r⟩ := $fv rfl; clear $fv)))
        k := k + 1; again := true; break
  -- Name what each enum's `to_wire` said about its byte.
  let mut ups : Nat := 0
  again := true
  while again do
    again := false
    let goal ← getMainGoal
    for decl in ← goal.withContext getLCtx do
      if decl.isImplementationDetail then continue
      let ty := (← instantiateMVars decl.type).headBeta
      if ty.isForall && ty.bindingBody!.isForall && ty.bindingBody!.bindingBody!.isAppOf ``minga_wire.Reads
          && !(decl.userName.toString.startsWith "U") then
        goal.withContext do
          let g ← goal.rename decl.fvarId (Name.mkSimple s!"U{ups}")
          replaceMainGoal [g]
        ups := ups + 1; again := true; break
  let run (label : String) (tac : TacticM Unit) : TacticM Unit := do
    try tac catch ex => throwError "rt_dec: {label}: {ex.toMessageData}\n{← getMainGoal}"
  run "joining the bytes" (tac := do
    evalTactic (← `(tactic| refine Wrote.intro _ (by simp only [*, List.append_assoc]; rfl) ?_)))
  run "intro" (tac := do evalTactic (← `(tactic| intro c tail hc)))
  run "assoc" (tac := do evalTactic (← `(tactic| try simp only [List.append_assoc] at hc)))
  run "unfold" (tac := do evalTactic (← `(tactic| unfold $dec)))
  -- Defaults of closed enums the decoder starts from.
  for c in (← instantiateMVars (← (← getMainGoal).getType)).getUsedConstants do
    if c.getString! == "default" && c.getPrefix.getString! == "CoreDefaultDefault" && (c.components.contains `enums) then
      evalTactic (← `(tactic| try simp only [$(mkIdent c):ident, bind_ok, bind_tc_ok]))
  -- Defaults the decoder starts from, when an inversion has named them.
  for decl in ← (← getMainGoal).withContext getLCtx do
    if decl.isImplementationDetail then continue
    let ty ← instantiateMVars decl.type
    if ty.isAppOfArity ``Eq 3 && ty.appFn!.appArg!.isConst then
      let h ← (← getMainGoal).withContext (Term.exprToSyntax (mkFVar decl.fvarId))
      let .const dflt _ := ty.appFn!.appArg! | continue
      evalTactic (← `(tactic| first
        | (have hd := $h; simp only [$(mkIdent dflt):ident, Result.ok.injEq] at hd; subst hd)
        | (try simp only [$h:term, bind_ok, bind_tc_ok])))
  for i in [0:k] do
    let r := mkIdent (Name.mkSimple s!"R{i}")
    let c' := mkIdent (Name.mkSimple s!"c{i}")
    let e := mkIdent (Name.mkSimple s!"d{i}")
    let hb := mkIdent (Name.mkSimple s!"hb{i}")
    run s!"reader {i}" (tac := do
      -- The byte may be an enum's: then it is read through the enum's reader.
      let mut done := false
      for j in [0:ups] do
        let u := mkIdent (Name.mkSimple s!"U{j}")
        if done then break
        try
          Term.withoutErrToSorry <| withoutRecover <| evalTactic (← `(tactic| obtain ⟨$c', $e, $hb, hc⟩ := ($u _ $r) _ _ hc))
          done := true
        catch _ => pure ()
      unless done do evalTactic (← `(tactic| obtain ⟨$c', $e, $hb, hc⟩ := $r _ _ hc)))
    run s!"reducing after reader {i}" (tac := do
      evalTactic (← `(tactic| simp only [$e:ident, bind_ok, bind_tc_ok, Aeneas.Std.uncurry_apply_pair]))
      evalTactic (← `(tactic| try rw [ite_eq_left (by assumption)]))
      evalTactic (← `(tactic| try rw [ite_eq_right (by assumption)])))
  run "closing" (tac := do
    evalTactic (← `(tactic| refine ⟨_, ?_, by simp only [*], hc⟩))
    evalTactic (← `(tactic| first | rfl | (cases ‹_›; rfl))))

/-! ## Counted arrays -/

/-- `dec` reads `bs` back as the list `l`: `bs` is one encoding per element, joined. -/
def ReadsAll {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (l : List T) (bs : List U8) : Prop :=
  ∃ parts : List (List U8), bs = parts.flatten ∧ List.Forall₂ (Reads dec) l parts

theorem ReadsAll.snoc {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {l : List T} {v : T} {bs bs' : List U8} (h : ReadsAll dec l bs) (hv : Reads dec v bs') :
    ReadsAll dec (l ++ [v]) (bs ++ bs') := by
  obtain ⟨parts, rfl, hp⟩ := h
  refine ⟨parts ++ [bs'], by simp, ?_⟩
  exact List.rel_append hp (List.Forall₂.cons hv List.Forall₂.nil)

/-- The loop body every `write_array_*` runs, over any element encoder. -/
def writeArrayBody {T : Type}
    (enc : T → alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (items : Slice T) (out : alloc.vec.Vec U8) (index : Usize) :
    Result (ControlFlow (alloc.vec.Vec U8 × Usize) (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)) := do
  let i := Slice.len items
  if index < i
  then
    let kh ← Slice.index_usize items index
    let (r, out1) ← enc kh out
    match r with
    | core.result.Result.Ok _ =>
      let index1 ← index + 1#usize
      ok (ControlFlow.cont (out1, index1))
    | core.result.Result.Err _ => ok (ControlFlow.done (r, out1))
  else ok (ControlFlow.done (core.result.Result.Ok (), out))

/-- Every `write_array_*`, over any count writer and element encoder. -/
def writeArray {T : Type}
    (wc : alloc.vec.Vec U8 → Usize → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (enc : T → alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (out : alloc.vec.Vec U8) (items : Slice T) :
    Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8) := do
  let i := Slice.len items
  let (r, out1) ← wc out i
  match r with
  | core.result.Result.Ok _ =>
    loop (fun (out1, index1) => writeArrayBody enc items out1 index1) (out1, 0#usize)
  | core.result.Result.Err _ => ok (r, out1)

/-- The loop body every `read_array_*` runs, over any element decoder. -/
def readArrayBody {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (count : Usize) (cursor : codec.Cursor) (items : alloc.vec.Vec T) (index : Usize) :
    Result (ControlFlow (codec.Cursor × alloc.vec.Vec T × Usize)
      (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)) := do
  if index < count
  then
    let (r, cursor1) ← dec cursor
    match r with
    | core.result.Result.Ok v =>
      let items1 ← alloc.vec.Vec.push items v
      let index1 ← index + 1#usize
      ok (ControlFlow.cont (cursor1, items1, index1))
    | core.result.Result.Err e => ok (ControlFlow.done (core.result.Result.Err e, cursor1))
  else ok (ControlFlow.done (core.result.Result.Ok items, cursor))

/-- Every `read_array_*`, over any count reader, loop `lp` and fewest bytes `K` per element. -/
def readArray {T : Type} {ty : UScalarTy}
    (rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor))
    (lp : codec.Cursor → Usize → alloc.vec.Vec T → Usize →
      Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)) (K : Usize)
    (cursor : codec.Cursor) : Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor) := do
  let (r, cursor1) ← rc cursor
  match r with
  | core.result.Result.Ok v =>
    let count ← lift (UScalar.cast .Usize v)
    let i ← codec.Cursor.remaining cursor1
    let i1 ← i / K
    if count > i1
    then ok (core.result.Result.Err codec.ErrorKind.CountExceedsWindow, cursor1)
    else lp cursor1 count (alloc.vec.Vec.new T) 0#usize
  | core.result.Result.Err e => ok (core.result.Result.Err e, cursor1)

/-- The loop every `read_array_*` runs. -/
def readArrayLoop {T : Type} (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (cursor : codec.Cursor) (count : Usize) (items : alloc.vec.Vec T) (index : Usize) :
    Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor) :=
  loop (fun x => readArrayBody dec count x.1 x.2.1 x.2.2) (cursor, items, index)

theorem Wrote.refl (out : alloc.vec.Vec U8) {P : List U8 → Prop} (h : P []) : Wrote out out P := ⟨[], by simp, h⟩

theorem writeArray.loop_wrote {T : Type}
    {enc : T → alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {Q : T → Prop}
    (henc : ∀ v, Q v → ∀ out, Returns (enc v out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads dec v)))
    (items : Slice T) (hQ : ∀ v ∈ items.val, Q v) (out0 : alloc.vec.Vec U8) :
    Returns (loop (fun (out1, index1) => writeArrayBody enc items out1 index1) (out0, 0#usize))
      (fun p => p.1 = .Ok () → Wrote out0 p.2 (ReadsAll dec items.val)) := by
  apply Returns.loop (fun (p : alloc.vec.Vec U8 × Usize) => items.length - p.2.val)
    (fun p => p.2.val ≤ items.length ∧ Wrote out0 p.1 (ReadsAll dec (items.val.take p.2.val)))
  · rintro ⟨o, i⟩ ⟨hi, ho⟩ r hr
    simp only at hr hi ho
    unfold writeArrayBody at hr
    simp only at hr
    split at hr
    · rename_i hlt
      have hlt' : i.val < items.val.length := by scalar_tac
      obtain ⟨kh, hkh, hr⟩ := bind_ok_inv hr
      obtain ⟨⟨r1, out1⟩, he, hr⟩ := bind_ok_inv hr
      simp only [uncurry_apply_pair] at hr
      have hkh' : items.val[i.val]? = some kh := by
        unfold Slice.index_usize at hkh
        split at hkh
        · simp at hkh
        · rename_i x hx
          rw [Result.ok.injEq] at hkh
          subst hkh
          exact hx
      split at hr
      · obtain ⟨i1, hi1, hr⟩ := bind_ok_inv hr
        rw [Result.ok.injEq] at hr
        subst hr
        have hi1' := ok_post hi1 (Usize.add_spec (by scalar_tac))
        simp only
        refine ⟨⟨by scalar_tac, ?_⟩, by scalar_tac⟩
        obtain ⟨bs, e1, a1⟩ := ho
        obtain ⟨bs', e2, a2⟩ := henc kh (hQ kh (List.mem_of_getElem? hkh')) o _ he rfl
        refine ⟨bs ++ bs', by simp [e1, e2], ?_⟩
        rw [hi1', show (1#usize).val = 1 from rfl, List.take_add_one, hkh']
        exact a1.snoc a2
      · rw [Result.ok.injEq] at hr
        subst hr
        simp only
        intro h
        cases h
    · rw [Result.ok.injEq] at hr
      subst hr
      simp only
      intro _
      have : items.val.take i.val = items.val := List.take_of_length_le (by scalar_tac)
      rw [← this]
      exact ho
  · exact ⟨by simp, Wrote.refl out0 ⟨[], by simp, by simp⟩⟩

theorem readArray.loop_reads {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {l : List T} {parts : List (List U8)} (h : List.Forall₂ (Reads dec) l parts) :
    ∀ (count : Usize) (c : codec.Cursor) (items : alloc.vec.Vec T) (index : Usize) (tail : List U8),
      index.val + l.length = count.val → items.length + l.length ≤ Usize.max → c.Starts (parts.flatten ++ tail) →
      ∃ c' v', readArrayLoop dec c count items index = ok (core.result.Result.Ok v', c') ∧
        v'.val = items.val ++ l ∧ c'.bytes = c.bytes ∧ c'.Starts tail := by
  induction h with
  | nil =>
    intro count c items index tail hcount _ hc
    refine ⟨c, items, ?_, by simp, rfl, by simpa using hc⟩
    rw [readArrayLoop, Aeneas.Std.loop]
    have : ¬ index < count := by scalar_tac
    simp [readArrayBody, this]
  | @cons v p l ps hv _ ih =>
    intro count c items index tail hcount hlen hc
    obtain ⟨c1, e1, hb1, hs1⟩ := hv c (ps.flatten ++ tail) (by simpa [List.append_assoc] using hc)
    have hlt : index < count := by simp at hcount; scalar_tac
    obtain ⟨items1, ep, hp⟩ := spec_eq_ok (alloc.vec.Vec.push_spec items v (by simp at hlen; scalar_tac))
    obtain ⟨i1, ei, hi⟩ := spec_eq_ok (Usize.add_spec (x := index) (y := 1#usize) (by scalar_tac))
    obtain ⟨c', v', el, hv', hb', hs'⟩ := ih count c1 items1 i1 tail (by simp at hcount; scalar_tac)
      (by simp at hlen; simp [hp]; scalar_tac) hs1
    refine ⟨c', v', ?_, by simp [hv', hp], hb'.trans hb1, hs'⟩
    rw [readArrayLoop, Aeneas.Std.loop]
    simp [readArrayBody, hlt, e1, ep, ei]
    simpa [readArrayLoop, readArrayBody] using el

/-- Encodings that each take at least `K` bytes take at least `K` times their number. -/
theorem alloc.vec.Vec.push_ok' {T : Type} {v v' : alloc.vec.Vec T} {x : T} (h : alloc.vec.Vec.push v x = ok v') :
    v'.val = v.val ++ [x] := by
  unfold alloc.vec.Vec.push at h
  simp only at h
  split at h
  · rw [Result.ok.injEq] at h
    subst h
    simp
  · simp at h

/-- Every element of an array the general reader returned is a value the element decoder returned. -/
theorem readArray.produced {T : Type} {ty : UScalarTy}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize}
    {v : alloc.vec.Vec T} (h : Produced (readArray rc (readArrayLoop dec) K) v) : ∀ e ∈ v.val, Produced dec e := by
  obtain ⟨c, c', h⟩ := h
  unfold readArray at h
  obtain ⟨⟨r, c1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  cases r with
  | Err e => simp at h
  | Ok n =>
    simp only at h
    obtain ⟨count, _, h⟩ := bind_ok_inv h
    obtain ⟨i, _, h⟩ := bind_ok_inv h
    obtain ⟨i1, _, h⟩ := bind_ok_inv h
    split at h
    · simp at h
    · have key := Returns.loop (fun (p : codec.Cursor × alloc.vec.Vec T × Usize) => count.val - p.2.2.val)
        (fun p => ∀ e ∈ p.2.1.val, Produced dec e)
        (fun (y : core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor) =>
          ∀ v, y.1 = .Ok v → ∀ e ∈ v.val, Produced dec e)
        (fun x => readArrayBody dec count x.1 x.2.1 x.2.2) ?_ (c1, alloc.vec.Vec.new T, 0#usize)
        (by simp [alloc.vec.Vec.new]) _ h
      · exact key v rfl
      · rintro ⟨c, items, i⟩ hinv r hr
        simp only at hr hinv
        unfold readArrayBody at hr
        split at hr
        · rename_i hlt
          obtain ⟨⟨r1, c2⟩, hd, hr⟩ := bind_ok_inv hr
          simp only [uncurry_apply_pair] at hr
          cases r1 with
          | Ok x =>
            simp only at hr
            obtain ⟨items1, hp, hr⟩ := bind_ok_inv hr
            obtain ⟨i1, hi, hr⟩ := bind_ok_inv hr
            rw [Result.ok.injEq] at hr
            subst hr
            have hi' := (UScalar.add_equiv i 1#usize)
            rw [hi] at hi'
            simp at hi'
            simp only
            refine ⟨?_, by scalar_tac⟩
            intro e he
            rw [alloc.vec.Vec.push_ok' hp] at he
            rcases List.mem_append.mp he with he | he
            · exact hinv e he
            · simp at he
              subst he
              exact ⟨c, c2, hd⟩
          | Err e =>
            simp only at hr
            rw [Result.ok.injEq] at hr
            subst hr
            simp
        · rw [Result.ok.injEq] at hr
          subst hr
          simp only
          intro v hv
          cases hv
          exact hinv
theorem ReadsAll.min_len {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {K : Nat} (hmin : ∀ v bs, Reads dec v bs → K ≤ bs.length) {l : List T} {parts : List (List U8)}
    (h : List.Forall₂ (Reads dec) l parts) : K * l.length ≤ parts.flatten.length := by
  induction h with
  | nil => simp
  | @cons v p l ps hv _ ih =>
    have := hmin v p hv
    rw [List.flatten_cons, List.length_append, List.length_cons, Nat.mul_add]
    omega

theorem readArray.reads {T : Type} {ty : UScalarTy}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize}
    (hK : 0 < K.val) (hmin : ∀ v bs, Reads dec v bs → K.val ≤ bs.length)
    (hcast : ∀ n : UScalar ty, (UScalar.cast .Usize n).val = n.val)
    (v : alloc.vec.Vec T) (n : UScalar ty) (bsn bs : List U8) (hn : n.val = v.length) (hrn : Reads rc n bsn)
    (hall : ReadsAll dec v.val bs) : Reads (readArray rc (readArrayLoop dec) K) v (bsn ++ bs) := by
  intro c tail hc
  obtain ⟨parts, rfl, hparts⟩ := hall
  obtain ⟨c1, e1, hb1, hs1⟩ := hrn c (parts.flatten ++ tail) (by simpa [List.append_assoc] using hc)
  obtain ⟨i, ei, hi⟩ := spec_eq_ok (codec.Cursor.remaining.spec c1)
  obtain ⟨i1, ei1, hi1⟩ := UScalar.div_spec i (y := K) (by omega)
  have hlen := ReadsAll.min_len hmin hparts
  have hrem : parts.flatten.length ≤ i.val := by
    have := congrArg List.length hs1.2
    simp at this
    rw [hi]
    simp at *
    omega
  have hle : (UScalar.cast .Usize n).val ≤ i1.val := by
    have hvl : v.length = v.val.length := by simp [alloc.vec.Vec.length]
    rw [hcast, hi1, Nat.le_div_iff_mul_le hK, hn, hvl, Nat.mul_comm]
    omega
  obtain ⟨c', v', el, hv', hb', hs'⟩ := readArray.loop_reads hparts (UScalar.cast .Usize n) c1
    (alloc.vec.Vec.new T) 0#usize tail (by rw [hcast, hn]; simp [alloc.vec.Vec.length])
    (by simp [alloc.vec.Vec.new]) hs1
  have : v' = v := by
    apply alloc.vec.Vec.ext
    simpa [alloc.vec.Vec.new] using hv'
  subst this
  refine ⟨c', ?_, hb'.trans hb1, hs'⟩
  unfold readArray
  have hnot : ¬ UScalar.cast .Usize n > i1 := Nat.not_lt.mpr hle
  simp only [e1, lift, ei, ei1, bind_ok, Aeneas.Std.uncurry_apply_pair, hnot, ite_false, el]

theorem writeArray.wrote {T : Type} {ty : UScalarTy}
    {wc : alloc.vec.Vec U8 → Usize → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {enc : T → alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize}
    (hK : 0 < K.val) (hmin : ∀ v bs, Reads dec v bs → K.val ≤ bs.length)
    (hcast : ∀ n : UScalar ty, (UScalar.cast .Usize n).val = n.val)
    (hwc : ∀ out len, Returns (wc out len) (fun p => p.1 = .Ok () →
      ∃ n : UScalar ty, n.val = len.val ∧ Wrote out p.2 (Reads rc n)))
    {Q : T → Prop}
    (henc : ∀ v, Q v → ∀ out, Returns (enc v out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads dec v)))
    (out : alloc.vec.Vec U8) (v : alloc.vec.Vec T) (hQ : ∀ e ∈ v.val, Q e) :
    Returns (writeArray wc enc out (alloc.vec.Vec.deref v))
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads (readArray rc (readArrayLoop dec) K) v)) := by
  intro ⟨r, out'⟩ h hr
  unfold writeArray at h
  simp only at h
  obtain ⟨⟨r1, out1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  split at h
  · have hd : (alloc.vec.Vec.deref v).val = v.val := by simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]
    obtain ⟨n, hn, bsn, e1, rn⟩ := hwc out _ _ h1 rfl
    obtain ⟨bs, e2, rall⟩ := writeArray.loop_wrote henc (alloc.vec.Vec.deref v) (hd ▸ hQ) out1 _ h hr
    refine ⟨bsn ++ bs, by simp [e1, e2], readArray.reads hK hmin hcast v n bsn bs ?_ rn (hd ▸ rall)⟩
    rw [hn]
    simp [Slice.len, hd, alloc.vec.Vec.length]
  · rw [Result.ok.injEq] at h
    cases h
    cases hr

/-- A value `dec` reads back took at least the `L` bytes `dec` always moves on by, so at least any `K ≤ L`. Bytes too long to be a slice are longer than any `usize`. -/
theorem Reads.min_len {T : Type} {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {L : Nat} (K : Usize) (hKL : K.val ≤ L)
    (htotal : ∀ c : codec.Cursor, dec c ⦃ r after => after.bytes = c.bytes ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧ MingaProofs.OkForward r (c.pos.val + L) after.pos.val ⦄)
    (v : T) (bs : List U8) (h : Reads dec v bs) : K.val ≤ bs.length := by
  by_cases hbig : bs.length ≤ Usize.max
  · have hval : (Slice.from bs hbig).val = bs := Slice.from_val bs hbig
    have hlen : (Slice.from bs hbig).length = bs.length := by simp [Slice.length, hval]
    obtain ⟨c', e, hb, hs⟩ := h { bytes := Slice.from bs hbig, pos := 0#usize } []
      ⟨by simp, by simp [hval]⟩
    have ht := (ok_post e (htotal _)).2.2
    simp [MingaProofs.OkForward] at ht
    have hp := hs.1
    rw [hb] at hp
    have hp' : c'.pos.val ≤ bs.length := by simpa [hlen] using hp
    omega
  · scalar_tac

theorem cast_u8_usize (n : U8) : (UScalar.cast .Usize n).val = n.val := by simp
theorem cast_u16_usize (n : U16) : (UScalar.cast .Usize n).val = n.val := by simp
theorem cast_u32_usize (n : U32) : (UScalar.cast .Usize n).val = n.val := by simp

open Lean Meta Elab Command in
/-- For each closed enum `E` with a reader `read_e`, proves `E.to_wire.wrote`: the byte `to_wire` gives is read back by `read_e` as the same value. -/
elab "prove_enum_round_trips" : command => do
  let env ← getEnv
  let readers := (env.constants.map₁.toList.filterMap fun (fn, info) =>
    if (`minga_wire.generated.decode).isPrefixOf fn && !fn.isInternal && fn.getString!.startsWith "read_" then
      info.value?.bind fun v => (v.getUsedConstants.find? fun c => c.getString! == "from_wire").map fun c => (fn, c.getPrefix)
    else none).toArray.qsort (fun a b => a.1.toString < b.1.toString)
  for (reader, enum) in readers do
    let e := mkIdent enum
    let r := mkIdent reader
    let toWire := mkIdent (enum ++ `to_wire)
    let fromWire := mkIdent (enum ++ `from_wire)
    let thm := mkIdent (`_root_ ++ enum ++ `to_wire ++ `wrote)
    elabCommand (← `(command|
      set_option Elab.async false in
      theorem $thm (e : $e) : Returns ($toWire e)
          (fun i => ∀ bs, Reads codec.Cursor.read_u8 i bs → Reads $r e bs) := by
        intro i hi bs h c tail hc
        obtain ⟨c', d, hb, hs⟩ := h c tail hc
        refine ⟨c', ?_, hb, hs⟩
        unfold $r
        cases e <;> simp [$toWire:ident] at hi <;> subst hi <;> simp only [d, bind_ok, bind_tc_ok, Aeneas.Std.uncurry_apply_pair, $fromWire:ident] <;> split <;> first | (rename_i h; exact absurd h (by decide)) | (exfalso; solve_by_elim) | simp_all))

/-- The form of `writeArray.wrote` a translated array writer and reader are proved from: each is shown to be the general one, then the general theorem applies. -/
theorem writeArray.wrote_of {T : Type} {ty : UScalarTy}
    {wc : alloc.vec.Vec U8 → Usize → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {enc : T → alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize} {L : Nat}
    {wr : alloc.vec.Vec U8 → Slice T → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {rd : codec.Cursor → Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    {lp : codec.Cursor → Usize → alloc.vec.Vec T → Usize →
      Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    (hlp : lp = readArrayLoop dec) (hrd : rd = readArray rc lp K) (hwr : wr = writeArray wc enc)
    (hK : 0 < K.val) (hKL : K.val ≤ L)
    (htotal : ∀ c : codec.Cursor, dec c ⦃ r after => after.bytes = c.bytes ∧
      after.pos.val ≤ max c.pos.val c.bytes.length ∧ MingaProofs.OkForward r (c.pos.val + L) after.pos.val ⦄)
    (hcast : ∀ n : UScalar ty, (UScalar.cast .Usize n).val = n.val)
    (hwc : ∀ out len, Returns (wc out len) (fun p => p.1 = .Ok () →
      ∃ n : UScalar ty, n.val = len.val ∧ Wrote out p.2 (Reads rc n)))
    {Q : T → Prop}
    (henc : ∀ v, Q v → ∀ out, Returns (enc v out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads dec v)))
    (out : alloc.vec.Vec U8) (v : alloc.vec.Vec T) (hQ : Produced rd v → ∀ e ∈ v.val, Produced dec e → Q e)
    (hp : (∀ e, Q e) ∨ Produced rd v) :
    Returns (wr out (alloc.vec.Vec.deref v)) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads rd v)) := by
  subst hlp hrd hwr
  refine writeArray.wrote hK (Reads.min_len K hKL htotal) hcast hwc henc out v ?_
  rcases hp with hall | hp
  · exact fun e _ => hall e
  · exact fun e he => hQ hp e he (readArray.produced hp e he)

open Lean in
/-- Proves a translated array writer and reader are the general ones, then applies the general theorem. -/
syntax "array_round_trip " ident ident ident ident ident ident ident ident ident ident : tactic
open Lean in
macro_rules
  | `(tactic| array_round_trip $wr $wrLoop $wrBody $rd $rdLoop $rdBody $enc $dec $rc $wc) =>
    `(tactic| (
      apply writeArray.wrote_of (htotal := $(mkIdent (dec.getId ++ `total))) (rc := $rc) (wc := $wc) (lp := $rdLoop)
        (enc := $enc) (dec := $dec)
      case hlp =>
        funext c count items index
        unfold $rdLoop readArrayLoop
        congr 1
        funext ⟨a, b, i⟩
        show $rdBody count a b i = readArrayBody _ count a b i
        unfold $rdBody readArrayBody
        split
        · congr 1
          funext ⟨r, c1⟩
          cases r <;> rfl
        · rfl
      case hrd =>
        funext c
        unfold $rd readArray
        congr 1
        funext ⟨r, c1⟩
        cases r <;> rfl
      case hwr =>
        funext out items
        unfold $wr $wrLoop $wrBody writeArray writeArrayBody
        rfl
      case hK => decide
      case hKL => decide
      case hcast => first | exact cast_u8_usize | exact cast_u16_usize | exact cast_u32_usize
      case hwc =>
        first | exact codec.write_count_u8.wrote | exact codec.write_count_u16.wrote | exact codec.write_count_u32.wrote))

/-! ## The one array of plain integers

`write_array_u8_u16` writes `u16`s with `write_u16`, which cannot fail, so its loop is not the general one. Its reader is. -/

theorem generated.encode.write_array_u8_u16_loop.wrote (items : Slice U16) (out0 : alloc.vec.Vec U8) :
    Returns (generated.encode.write_array_u8_u16_loop out0 items 0#usize)
      (fun o => Wrote out0 o (ReadsAll codec.Cursor.read_u16 items.val)) := by
  unfold generated.encode.write_array_u8_u16_loop
  apply Returns.loop (fun (p : alloc.vec.Vec U8 × Usize) => items.length - p.2.val)
    (fun p => p.2.val ≤ items.length ∧ Wrote out0 p.1 (ReadsAll codec.Cursor.read_u16 (items.val.take p.2.val)))
  · rintro ⟨o, i⟩ ⟨hi, ho⟩ r hr
    simp only at hr hi ho
    unfold generated.encode.write_array_u8_u16_loop.body at hr
    simp only at hr
    split at hr
    · rename_i hlt
      have hlt' : i.val < items.val.length := by scalar_tac
      obtain ⟨kh, hkh, hr⟩ := bind_ok_inv hr
      obtain ⟨out1, he, hr⟩ := bind_ok_inv hr
      obtain ⟨i1, hi1, hr⟩ := bind_ok_inv hr
      rw [Result.ok.injEq] at hr
      subst hr
      have hkh' : items.val[i.val]? = some kh := by
        unfold Slice.index_usize at hkh
        split at hkh
        · simp at hkh
        · rename_i x hx
          rw [Result.ok.injEq] at hkh
          subst hkh
          exact hx
      have hi1' := ok_post hi1 (Usize.add_spec (by scalar_tac))
      simp only
      refine ⟨⟨by scalar_tac, ?_⟩, by scalar_tac⟩
      obtain ⟨bs, e1, a1⟩ := ho
      obtain ⟨bs', e2, a2⟩ := codec.write_u16.wrote o kh _ he
      refine ⟨bs ++ bs', by simp [e1, e2], ?_⟩
      rw [hi1', show (1#usize).val = 1 from rfl, List.take_add_one, hkh']
      exact a1.snoc a2
    · rw [Result.ok.injEq] at hr
      subst hr
      simp only
      have : items.val.take i.val = items.val := List.take_of_length_le (by scalar_tac)
      rw [← this]
      exact ho
  · exact ⟨by simp, Wrote.refl out0 ⟨[], by simp, by simp⟩⟩

theorem codec.Cursor.read_u16.min_len (v : U16) (bs : List U8) (h : Reads codec.Cursor.read_u16 v bs) :
    (2#usize).val ≤ bs.length := by
  refine Reads.min_len (L := 2) 2#usize (by decide) (fun c => ?_) v bs h
  refine WP.spec_mono (codec.Cursor.read_u16.spec c) ?_
  rintro ⟨r, c'⟩ ⟨hb, h⟩
  cases r <;> simp_all [MingaProofs.OkForward] <;> scalar_tac

theorem generated.encode.write_array_u8_u16.wrote (out : alloc.vec.Vec U8) (v : alloc.vec.Vec U16) :
    Returns (generated.encode.write_array_u8_u16 out (alloc.vec.Vec.deref v))
      (fun p => p.1 = .Ok () → Wrote out p.2 (Reads generated.decode.read_array_u8_u16 v)) := by
  have hrd : generated.decode.read_array_u8_u16 =
      readArray codec.Cursor.read_u8 (readArrayLoop codec.Cursor.read_u16) 2#usize := by
    have hlp : generated.decode.read_array_u8_u16_loop = readArrayLoop codec.Cursor.read_u16 := by
      funext c count items index
      unfold generated.decode.read_array_u8_u16_loop readArrayLoop
      congr 1
      funext ⟨a, b, i⟩
      show generated.decode.read_array_u8_u16_loop.body count a b i = readArrayBody _ count a b i
      unfold generated.decode.read_array_u8_u16_loop.body readArrayBody
      split
      · congr 1
        funext ⟨r, c1⟩
        cases r <;> rfl
      · rfl
    funext c
    unfold generated.decode.read_array_u8_u16 readArray
    rw [hlp]
    congr 1
    funext ⟨r, c1⟩
    cases r <;> rfl
  rw [hrd]
  intro ⟨r, out'⟩ h hr
  unfold generated.encode.write_array_u8_u16 at h
  simp only at h
  obtain ⟨⟨r1, out1⟩, h1, h⟩ := bind_ok_inv h
  simp only [uncurry_apply_pair] at h
  split at h
  · obtain ⟨n, hn, bsn, e1, rn⟩ := codec.write_count_u8.wrote out _ _ h1 rfl
    obtain ⟨out2, h2, h⟩ := bind_ok_inv h
    rw [Result.ok.injEq] at h
    cases h
    obtain ⟨bs, e2, rall⟩ := generated.encode.write_array_u8_u16_loop.wrote (alloc.vec.Vec.deref v) out1 _ h2
    have hd : (alloc.vec.Vec.deref v).val = v.val := by simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]
    refine ⟨bsn ++ bs, by simp [e1, e2], readArray.reads (by decide) codec.Cursor.read_u16.min_len cast_u8_usize v n bsn bs ?_ rn (hd ▸ rall)⟩
    rw [hn]
    simp [Slice.len, hd, alloc.vec.Vec.length]
  · rw [Result.ok.injEq] at h
    cases h
    cases hr
open Lean Meta Elab Command in
/-- Proves `f.wrote` for every generated encoder that has a decoder of the same name, and for every array writer: what the encoder appended is read back by the decoder as the value it was given. Encoders are taken callee first, so each proof has the theorems of what it calls. Fails, with the reason, for a pair it cannot prove unless the pair is named after `except`, and fails for a name after `except` that it did prove, so the list cannot go stale. -/
elab "prove_round_trips" " except " known:ident* : command => do
  let fns ← liftTermElabM (MingaProofs.translatedFunctions `minga_wire.generated.encode)
  let mut proved : Nat := 0
  let mut failed : Array Name := #[]
  let mut reasons : Array MessageData := #[]
  let mut conditional : Array Name := #[]
  for fn in fns do
    let last := fn.getString!
    let env ← getEnv
    if env.contains (fn ++ `wrote) then continue
    let thm := mkIdent (`_root_ ++ fn ++ `wrote)
    let f := mkIdent (`_root_ ++ fn)
    let mut cmds : Array Syntax := #[]
    if last.startsWith "write_array_" && !last.endsWith "_loop" then
      let rd := `minga_wire.generated.decode ++ Name.mkSimple ("read" ++ (last.drop 5).toString)
      unless env.contains rd do continue
      let width := ((last.drop 12).toString.splitOn "_").head!
      let (rc, wc) := match width with
        | "u8" => (``minga_wire.codec.Cursor.read_u8, ``minga_wire.codec.write_count_u8)
        | "u16" => (``minga_wire.codec.Cursor.read_u16, ``minga_wire.codec.write_count_u16)
        | _ => (``minga_wire.codec.Cursor.read_u32, ``minga_wire.codec.write_count_u32)
      let used (c : Name) (pre : String) (ns : Name) : Option Name :=
        ((env.find? c).bind (·.value?)).bind fun v =>
          v.getUsedConstants.find? fun u => ns.isPrefixOf u && u.getString!.startsWith pre && !(u.getString!.startsWith (pre ++ "array"))
      let wrBody := fn.appendAfter "_loop" ++ `body
      let rdBody := rd.appendAfter "_loop" ++ `body
      let some enc := used wrBody "encode_" `minga_wire.generated.encode
        | do failed := failed.push fn; reasons := reasons.push m!"{fn}: its elements are not written by an encoder"; continue
      let some dec := used rdBody "decode_" `minga_wire.generated.decode
        | do failed := failed.push fn; reasons := reasons.push m!"{fn}: its elements are not read by a decoder"; continue
      let art ← `(tactic|
          array_round_trip $f $(mkIdent (`_root_ ++ fn.appendAfter "_loop")) $(mkIdent (`_root_ ++ wrBody))
            $(mkIdent (`_root_ ++ rd)) $(mkIdent (`_root_ ++ rd.appendAfter "_loop")) $(mkIdent (`_root_ ++ rdBody))
            $(mkIdent (`_root_ ++ enc)) $(mkIdent (`_root_ ++ dec)) $(mkIdent rc) $(mkIdent wc))
      let encW := mkIdent (`_root_ ++ enc ++ `wrote)
      cmds := #[
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (out : alloc.vec.Vec U8) (v : alloc.vec.Vec _) :
              Returns ($f out (alloc.vec.Vec.deref v))
                (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $(mkIdent (`_root_ ++ rd)) v)) := by
            $art:tactic
            case Q => exact fun _ => True
            case henc => exact fun v _ => $encW v
            case hQ => exact fun _ _ _ _ => trivial
            case hp => exact Or.inl fun _ => trivial),
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (out : alloc.vec.Vec U8) (v : alloc.vec.Vec _)
              (hp : Produced $(mkIdent (`_root_ ++ rd)) v) :
              Returns ($f out (alloc.vec.Vec.deref v))
                (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $(mkIdent (`_root_ ++ rd)) v)) := by
            $art:tactic
            case Q => exact Produced $(mkIdent (`_root_ ++ dec))
            case henc => exact fun v hv out => $encW v out hv
            case hQ => exact fun _ _ _ h => h
            case hp => exact Or.inr hp)]
    else if last.startsWith "encode_" then
      let dec := `minga_wire.generated.decode ++ Name.mkSimple ("decode_" ++ (last.drop 7).toString)
      unless env.contains dec do continue
      -- A sectioned message patches its count and lengths in place; `prove_sectioned_round_trips` proves those.
      if env.contains (dec.appendAfter "_section") then continue
      let d := mkIdent (`_root_ ++ dec)
      cmds := #[
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (value : _) (out : alloc.vec.Vec U8) :
              Returns ($f value out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $d value)) := by
            unfold $f
            rt_enc
            rt_dec $d),
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (value : alloc.vec.Vec _) (out : alloc.vec.Vec U8) :
              Returns ($f (alloc.vec.Vec.deref value) out)
                (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $d value)) := by
            unfold $f
            refine Returns.mono (by wrote_lemma) ?_
            intro p hp h
            obtain ⟨bs, e, R⟩ := hp h
            exact ⟨bs, e, Reads.of_eq (by intro c; unfold $d; rfl) R⟩),
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (value : _) (out : alloc.vec.Vec U8) (hp : Produced $d value) :
              Returns ($f value out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $d value)) := by
            obtain ⟨c0, c0', hp⟩ := hp
            unfold $d at hp
            inv_run hp
            all_goals (
              unfold $f
              dsimp only
              rt_enc
              all_goals rt_dec $d)),
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $thm (value : alloc.vec.Vec _) (out : alloc.vec.Vec U8) (hp : Produced $d value) :
              Returns ($f (alloc.vec.Vec.deref value) out)
                (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $d value)) := by
            obtain ⟨c0, c0', hp⟩ := hp
            unfold $d at hp
            unfold $f
            refine Returns.mono (by wrote_lemma) ?_
            intro p hp h
            obtain ⟨bs, e, R⟩ := hp h
            exact ⟨bs, e, Reads.of_eq (by intro c; unfold $d; rfl) R⟩)]
    else continue
    let saved ← get
    let mut ok := false
    let mut why := ""
    for cmd in cmds do
      if ok then break
      set saved
      elabCommand cmd
      if (← get).messages.hasErrors && !saved.messages.hasErrors then
        let msgs := (← get).messages.toList.drop saved.messages.toList.length
        if let some m := msgs.find? (·.severity == .error) then
          why := why ++ " || " ++ ((← m.data.toString).take 1500).toString
      else ok := true
    if ok then
      proved := proved + 1
      let thm := fn ++ `wrote
      let extra := (← liftCoreM (collectAxioms thm)).filter (!MingaProofs.standardAxioms.contains ·)
      unless extra.isEmpty do logError m!"{thm} depends on {extra}"
      if ((← getEnv).find? thm).any (·.type.getUsedConstants.contains ``minga_wire.Produced) then
        conditional := conditional.push fn
    else
      set saved
      failed := failed.push fn
      reasons := reasons.push m!"{fn}: {why}"
  let short (n : Name) : Name := n.replacePrefix `minga_wire.generated.encode .anonymous
  let known := known.map (·.getId)
  let surprises := (failed.zip reasons).filter fun (fn, _) => !known.contains (short fn)
  let stale := known.filter fun k => !failed.any (short · == k)
  unless surprises.isEmpty do
    logError m!"no round trip could be proved for: {MessageData.joinSep (surprises.map (·.2)).toList "\n"}"
  unless stale.isEmpty do
    logError m!"listed as having no round trip, but proved or not an encoder: {stale}"
  logInfo m!"round trips proved for {proved} encoders and array writers; for values a decoder can return only: {conditional.map short}; not proved, as listed: {failed.map short}"

prove_enum_round_trips
prove_round_trips except

/-! ## Sectioned messages

`gui_gutter`, `gui_picker` and `gui_surface_layout` are a section count and then sections of `id`, body length, body, each section optional. Their encoders do not only append: they push a placeholder count and placeholder lengths and overwrite them once the bytes after them are written (`patch_len16`, `patch_len32`, and an indexed store for the count). So this part says what the bytes are after the overwrite. `patch_len*.patched` gives the bytes of a slice after a length is patched in, `writeSection*.wrote` turns that into "one section whose body the body decoder reads", `next_section.reads*` and a lemma per section show the section decoder reads such a section into its field, and `LoopRuns` adds the sections up through the decoder's loop. `prove_sectioned_round_trips` states and proves all of it for each sectioned message. -/

theorem codec.Cursor.Starts.length {c : codec.Cursor} {l : List U8} (h : c.Starts l) :
    c.bytes.length = c.pos.val + l.length := by
  obtain ⟨h1, h2⟩ := h
  have := congrArg List.length h2
  simp at this
  scalar_tac

/-- A cursor that starts with nothing is at its end. -/
theorem codec.Cursor.Starts.at_end {c : codec.Cursor} (h : c.Starts []) : c.pos.val = c.bytes.length := by
  have := h.length
  simp at this
  scalar_tac

/-- A cursor cut off just past `bs` starts with `bs` and nothing else. -/
theorem codec.Cursor.Starts.window {c w : codec.Cursor} {bs tail : List U8} (h : c.Starts (bs ++ tail))
    (hp : w.pos = c.pos) (hb : w.bytes.val = c.bytes.val.take (c.pos.val + bs.length)) : w.Starts bs := by
  have hl := h.length
  obtain ⟨h1, h2⟩ := h
  constructor
  · simp [Slice.length, hb, hp] at hl ⊢
    scalar_tac
  · rw [hb, hp, List.drop_take, h2]
    simp

/-- The same bytes, `bs` further on. -/
theorem codec.Cursor.Starts.advance {c c' : codec.Cursor} {bs tail : List U8} (h : c.Starts (bs ++ tail))
    (hb : c'.bytes = c.bytes) (hp : c'.pos.val = c.pos.val + bs.length) : c'.Starts tail := by
  have hl := h.length
  obtain ⟨h1, h2⟩ := h
  constructor
  · simp [hb, hp] at hl ⊢
    scalar_tac
  · rw [hb, hp, ← List.drop_drop, h2]
    simp

/-- What `next_section` does at a section with a two-byte length: it hands back the id and a cursor over exactly the body, and moves past the body. -/
theorem framing.next_section.reads16 (id : U8) (n : U16) (hi lo : U8) (hhi : hi.bv = (n.bv >>> 8).setWidth 8)
    (hlo : lo.bv = n.bv.setWidth 8) (bs tail : List U8) (hn : n.val = bs.length) (c : codec.Cursor)
    (hc : c.Starts (id :: hi :: lo :: (bs ++ tail))) :
    ∃ w c', framing.next_section c false = ok (.Ok (id, w), c') ∧ c'.bytes = c.bytes ∧ c'.Starts tail ∧
      w.Starts bs := by
  obtain ⟨c1, e1, hb1, hs1⟩ := codec.Cursor.read_u8.reads id c (hi :: lo :: (bs ++ tail)) hc
  obtain ⟨c2, e2, hb2, hs2⟩ := codec.Cursor.read_u16.reads n hi lo hhi hlo c1 (bs ++ tail) hs1
  have hlen := hs2.length
  have hspec : framing.next_section c false ⦃ r c' => (∃ w, r = .Ok (id, w) ∧ w.Starts bs) ∧ c'.bytes = c.bytes ∧
      c'.Starts tail ⦄ := by
    unfold framing.next_section
    simp [e1, e2]
    step*
    · subst_vars
      simp only [] at r2_post
      have hl : (UScalar.cast UScalarTy.Usize n).val = bs.length := by simp [hn]
      refine ⟨⟨_, rfl, hs2.window r2_post.2.1 (by rw [r2_post.2.2, hl])⟩, by rw [hb2, hb1], hs2.advance rfl (by simp [i_post, hl])⟩
  obtain ⟨⟨r, c'⟩, he, ⟨w, hr, hw⟩, hb, hs⟩ := spec_eq_ok hspec
  subst hr
  exact ⟨w, c', he, hb, hs, hw⟩

/-- What `next_section` does at a section with a four-byte length: it hands back the id and a cursor over exactly the body, and moves past the body. -/
theorem framing.next_section.reads32 (id : U8) (n : U32) (x0 x1 x2 x3 : U8) (h0 : x0.bv = (n.bv >>> 24).setWidth 8)
    (h1 : x1.bv = (n.bv >>> 16).setWidth 8) (h2 : x2.bv = (n.bv >>> 8).setWidth 8) (h3 : x3.bv = n.bv.setWidth 8) (bs tail : List U8) (hn : n.val = bs.length) (c : codec.Cursor)
    (hc : c.Starts (id :: x0 :: x1 :: x2 :: x3 :: (bs ++ tail))) :
    ∃ w c', framing.next_section c true = ok (.Ok (id, w), c') ∧ c'.bytes = c.bytes ∧ c'.Starts tail ∧
      w.Starts bs := by
  obtain ⟨c1, e1, hb1, hs1⟩ := codec.Cursor.read_u8.reads id c (x0 :: x1 :: x2 :: x3 :: (bs ++ tail)) hc
  obtain ⟨c2, e2, hb2, hs2⟩ := codec.Cursor.read_u32.reads n x0 x1 x2 x3 h0 h1 h2 h3 c1 (bs ++ tail) hs1
  have hlen := hs2.length
  have hspec : framing.next_section c true ⦃ r c' => (∃ w, r = .Ok (id, w) ∧ w.Starts bs) ∧ c'.bytes = c.bytes ∧
      c'.Starts tail ⦄ := by
    unfold framing.next_section
    simp [e1, e2]
    step*
    · subst_vars
      simp only [] at r2_post
      have hl : (UScalar.cast UScalarTy.Usize n).val = bs.length := by simp [hn]
      refine ⟨⟨_, rfl, hs2.window r2_post.2.1 (by rw [r2_post.2.2, hl])⟩, by rw [hb2, hb1], hs2.advance rfl (by simp [i_post, hl])⟩
  obtain ⟨⟨r, c'⟩, he, ⟨w, hr, hw⟩, hb, hs⟩ := spec_eq_ok hspec
  subst hr
  exact ⟨w, c', he, hb, hs, hw⟩

theorem codec.patch_len16.patched (s : Slice U8) («at» : Usize) (pre : List U8) (a b : U8) (bs : List U8)
    (hs : s.val = pre ++ a :: b :: bs) (hat : «at».val = pre.length) :
    Returns (codec.patch_len16 s «at») (fun p => p.1 = .Ok () →
      ∃ (n : U16) (hi lo : U8), hi.bv = (n.bv >>> 8).setWidth 8 ∧ lo.bv = n.bv.setWidth 8 ∧ n.val = bs.length ∧
        p.2.val = pre ++ hi :: lo :: bs) := by
  apply Returns.of_spec
  have hl : s.length = pre.length + 2 + bs.length := by simp [Slice.length, hs]; omega
  unfold codec.patch_len16
  step*
  · writer_close
  · intro _
    refine ⟨UScalar.cast .U16 len, i6, i8, ?_, ?_, ?_, ?_⟩
    · simp only [i6_post, UScalar.cast_bv_eq, UScalarTy.numBits, i5_post1]
      ext i hi
      simp [BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
      omega
    · simp only [i8_post, UScalar.cast_bv_eq, UScalarTy.numBits]
      ext i hi
      simp [BitVec.getElem_setWidth]
    · simp; scalar_tac
    · subst_vars
      simp [hs, hat, i7_post]

set_option maxHeartbeats 2000000 in
theorem codec.patch_len32.patched (s : Slice U8) («at» : Usize) (pre : List U8) (a b c d : U8) (bs : List U8)
    (hs : s.val = pre ++ a :: b :: c :: d :: bs) (hat : «at».val = pre.length) :
    Returns (codec.patch_len32 s «at») (fun p => p.1 = .Ok () →
      ∃ (n : U32) (x0 x1 x2 x3 : U8), x0.bv = (n.bv >>> 24).setWidth 8 ∧ x1.bv = (n.bv >>> 16).setWidth 8 ∧
        x2.bv = (n.bv >>> 8).setWidth 8 ∧ x3.bv = n.bv.setWidth 8 ∧ n.val = bs.length ∧
        p.2.val = pre ++ x0 :: x1 :: x2 :: x3 :: bs) := by
  apply Returns.of_spec
  have hl : s.length = pre.length + 4 + bs.length := by simp [Slice.length, hs]; omega
  unfold codec.patch_len32
  step*
  case hbound => simp only [out3_post, out2_post, out1_post, Slice.set_length]; scalar_tac
  case hy => cases System.Platform.numBits_eq <;> simp [*]
  case hy => cases System.Platform.numBits_eq <;> simp [*]
  case hy => cases System.Platform.numBits_eq <;> simp [*]
  intro _
  refine ⟨UScalar.cast .U32 len, i6, i9, i12, i14, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp only [i6_post, UScalar.cast_bv_eq, UScalarTy.numBits, i5_post1]
    ext i hi
    simp [BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
    omega
  · simp only [i9_post, UScalar.cast_bv_eq, UScalarTy.numBits, i7_post1]
    ext i hi
    simp [BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
    omega
  · simp only [i12_post, UScalar.cast_bv_eq, UScalarTy.numBits, i10_post1]
    ext i hi
    simp [BitVec.getElem_setWidth, BitVec.getLsbD_ushiftRight]
    omega
  · simp only [i14_post, UScalar.cast_bv_eq, UScalarTy.numBits]
    ext i hi
    simp [BitVec.getElem_setWidth]
  · simp; scalar_tac
  · subst_vars
    simp [hs, hat, i8_post, i11_post, i13_post]

/-- What every `encode_*_section` does when its section is present: the id, a placeholder length, the body, then the length patched in. -/
def writeSection16 (id : U8) (enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (out : alloc.vec.Vec U8) : Result (core.result.Result U8 codec.TooLarge × alloc.vec.Vec U8) := do
  let out1 ← alloc.vec.Vec.push out id
  let «at» := alloc.vec.Vec.len out1
  let a := Array.repeat 2#usize 0#u8
  let s ← lift (Array.to_slice a)
  let out2 ← alloc.vec.Vec.extend_from_slice core.clone.CloneU8 out1 s
  let (r, out3) ← enc out2
  match r with
  | core.result.Result.Ok _ =>
    let (s2, deref_mut_back) ← lift (alloc.vec.Vec.deref_mut out3)
    let (r1, s3) ← codec.patch_len16 s2 «at»
    match r1 with
    | core.result.Result.Ok _ =>
      let out4 := deref_mut_back s3
      ok (core.result.Result.Ok 1#u8, out4)
    | core.result.Result.Err e =>
      let out4 := deref_mut_back s3
      ok (core.result.Result.Err e, out4)
  | core.result.Result.Err e => ok (core.result.Result.Err e, out3)

theorem alloc.vec.Vec.extend_from_slice_ok {v v' : alloc.vec.Vec U8} {s : Slice U8}
    (h : alloc.vec.Vec.extend_from_slice core.clone.CloneU8 v s = ok v') : v'.val = v.val ++ s.val := by
  by_cases hfit : v.length + s.length ≤ Usize.max
  · exact ok_post (P := fun v' => v'.val = v.val ++ s.val) h (alloc.vec.Vec.extend_from_slice.spec_u8 v s hfit)
  · unfold alloc.vec.Vec.extend_from_slice at h
    simp [hfit] at h

/-- The bytes of one section with a two-byte length: its id, the length of its body, and a body that `P` holds of. -/
def Section16 (id : U8) (P : List U8 → Prop) (S : List U8) : Prop :=
  ∃ (n : U16) (hi lo : U8) (bs : List U8), hi.bv = (n.bv >>> 8).setWidth 8 ∧ lo.bv = n.bv.setWidth 8 ∧
    n.val = bs.length ∧ S = id :: hi :: lo :: bs ∧ P bs

theorem writeSection16.wrote {id : U8}
    {enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)} {P : List U8 → Prop}
    (henc : ∀ o, Returns (enc o) (fun p => p.1 = .Ok () → Wrote o p.2 P)) (out : alloc.vec.Vec U8) :
    Returns (writeSection16 id enc out) (fun p => ∀ n, p.1 = .Ok n → n = 1#u8 ∧ Wrote out p.2 (Section16 id P)) := by
  intro y h
  unfold writeSection16 at h
  obtain ⟨out1, h1, h⟩ := bind_ok_inv h
  simp only at h
  obtain ⟨s, hs, h⟩ := bind_ok_inv h
  obtain ⟨out2, h2, h⟩ := bind_ok_inv h
  obtain ⟨⟨r, out3⟩, h3, h⟩ := bind_ok_inv h
  have e1 := alloc.vec.Vec.push_ok h1
  have e2 := alloc.vec.Vec.extend_from_slice_ok h2
  have es : s.val = [0#u8, 0#u8] := by rw [lift_ok hs]; simp [Array.to_slice]
  cases r with
  | Err e =>
    simp only [Result.ok.injEq, uncurry_apply_pair] at h
    subst h
    intro n hn
    cases hn
  | Ok u =>
    obtain ⟨⟨s2, back⟩, h4, h⟩ := bind_ok_inv h
    obtain ⟨⟨r1, s3⟩, h5, h⟩ := bind_ok_inv h
    obtain ⟨bs, e3, hP⟩ := henc out2 _ h3 rfl
    have e4 := lift_ok h4
    simp only [alloc.vec.Vec.deref_mut, Prod.mk.injEq] at e4
    obtain ⟨e4a, e4b⟩ := e4
    cases r1 with
    | Err e =>
      simp only [Result.ok.injEq, uncurry_apply_pair] at h
      subst h
      intro n hn
      cases hn
    | Ok u1 =>
      simp only [Result.ok.injEq, uncurry_apply_pair] at h
      subst h
      intro n hn
      simp only [core.result.Result.Ok.injEq] at hn
      refine ⟨hn.symm, ?_⟩
      have hpat := codec.patch_len16.patched s2 (alloc.vec.Vec.len out1) (out.val ++ [id]) 0#u8 0#u8 bs
        (by simp only at e3; rw [e4a, show out3.slice.val = out3.val from rfl, e3, e2, es, e1]; simp) (by have := congrArg List.length e1; simp at this ⊢; scalar_tac) _ h5 rfl
      obtain ⟨n16, hi, lo, hhi, hlo, hn16, hval⟩ := hpat
      refine ⟨id :: hi :: lo :: bs, ?_, n16, hi, lo, bs, hhi, hlo, hn16, rfl, hP⟩
      simp only at hval ⊢
      rw [e4b, show (alloc.vec.Vec.mk s3).val = s3.val from rfl, hval]
      simp

/-- What every `encode_*_section` does when its section is present: the id, a four-byte placeholder length, the body, then the length patched in. -/
def writeSection32 (id : U8) (enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (out : alloc.vec.Vec U8) : Result (core.result.Result U8 codec.TooLarge × alloc.vec.Vec U8) := do
  let out1 ← alloc.vec.Vec.push out id
  let «at» := alloc.vec.Vec.len out1
  let a := Array.repeat 4#usize 0#u8
  let s ← lift (Array.to_slice a)
  let out2 ← alloc.vec.Vec.extend_from_slice core.clone.CloneU8 out1 s
  let (r, out3) ← enc out2
  match r with
  | core.result.Result.Ok _ =>
    let (s2, deref_mut_back) ← lift (alloc.vec.Vec.deref_mut out3)
    let (r1, s3) ← codec.patch_len32 s2 «at»
    match r1 with
    | core.result.Result.Ok _ =>
      let out4 := deref_mut_back s3
      ok (core.result.Result.Ok 1#u8, out4)
    | core.result.Result.Err e =>
      let out4 := deref_mut_back s3
      ok (core.result.Result.Err e, out4)
  | core.result.Result.Err e => ok (core.result.Result.Err e, out3)

/-- The bytes of one section with a four-byte length: its id, the length of its body, and a body that `P` holds of. -/
def Section32 (id : U8) (P : List U8 → Prop) (S : List U8) : Prop :=
  ∃ (n : U32) (x0 x1 x2 x3 : U8) (bs : List U8), x0.bv = (n.bv >>> 24).setWidth 8 ∧
    x1.bv = (n.bv >>> 16).setWidth 8 ∧ x2.bv = (n.bv >>> 8).setWidth 8 ∧ x3.bv = n.bv.setWidth 8 ∧
    n.val = bs.length ∧ S = id :: x0 :: x1 :: x2 :: x3 :: bs ∧ P bs

theorem writeSection32.wrote {id : U8}
    {enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)} {P : List U8 → Prop}
    (henc : ∀ o, Returns (enc o) (fun p => p.1 = .Ok () → Wrote o p.2 P)) (out : alloc.vec.Vec U8) :
    Returns (writeSection32 id enc out) (fun p => ∀ n, p.1 = .Ok n → n = 1#u8 ∧ Wrote out p.2 (Section32 id P)) := by
  intro y h
  unfold writeSection32 at h
  obtain ⟨out1, h1, h⟩ := bind_ok_inv h
  simp only at h
  obtain ⟨s, hs, h⟩ := bind_ok_inv h
  obtain ⟨out2, h2, h⟩ := bind_ok_inv h
  obtain ⟨⟨r, out3⟩, h3, h⟩ := bind_ok_inv h
  have e1 := alloc.vec.Vec.push_ok h1
  have e2 := alloc.vec.Vec.extend_from_slice_ok h2
  have es : s.val = [0#u8, 0#u8, 0#u8, 0#u8] := by rw [lift_ok hs]; simp [Array.to_slice]
  cases r with
  | Err e =>
    simp only [Result.ok.injEq, uncurry_apply_pair] at h
    subst h
    intro n hn
    cases hn
  | Ok u =>
    obtain ⟨⟨s2, back⟩, h4, h⟩ := bind_ok_inv h
    obtain ⟨⟨r1, s3⟩, h5, h⟩ := bind_ok_inv h
    obtain ⟨bs, e3, hP⟩ := henc out2 _ h3 rfl
    have e4 := lift_ok h4
    simp only [alloc.vec.Vec.deref_mut, Prod.mk.injEq] at e4
    obtain ⟨e4a, e4b⟩ := e4
    cases r1 with
    | Err e =>
      simp only [Result.ok.injEq, uncurry_apply_pair] at h
      subst h
      intro n hn
      cases hn
    | Ok u1 =>
      simp only [Result.ok.injEq, uncurry_apply_pair] at h
      subst h
      intro n hn
      simp only [core.result.Result.Ok.injEq] at hn
      refine ⟨hn.symm, ?_⟩
      have hpat := codec.patch_len32.patched s2 (alloc.vec.Vec.len out1) (out.val ++ [id]) 0#u8 0#u8 0#u8 0#u8 bs
        (by simp only at e3; rw [e4a, show out3.slice.val = out3.val from rfl, e3, e2, es, e1]; simp) (by have := congrArg List.length e1; simp at this ⊢; scalar_tac) _ h5 rfl
      obtain ⟨n32, x0, x1, x2, x3, h0, h1', h2', h3', hn32, hval⟩ := hpat
      refine ⟨id :: x0 :: x1 :: x2 :: x3 :: bs, ?_, n32, x0, x1, x2, x3, bs, h0, h1', h2', h3', hn32, rfl, hP⟩
      simp only at hval ⊢
      rw [e4b, show (alloc.vec.Vec.mk s3).val = s3.val from rfl, hval]
      simp

/-- A section decoder `sec` reads the bytes `bs` as one section and changes the message by `g`. -/
def SecReads {M : Type} (sec : codec.Cursor → M → Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × M))
    (g : M → M) (bs : List U8) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8) (m : M), c.Starts (bs ++ tail) →
    ∃ c', sec c m = ok (.Ok (), c', g m) ∧ c'.bytes = c.bytes ∧ c'.Starts tail

/-- The section loop `lp`, started at the bytes `bs` with at least `k` sections still to read, gets past `bs` in `k` rounds and has changed the message by `g`. -/
def LoopRuns {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (g : M → M) (bs : List U8) (k : Nat) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8) (m : M) (count index : U8), c.Starts (bs ++ tail) →
    index.val + k ≤ count.val →
    ∃ (c' : codec.Cursor) (index' : U8), lp c count m index = lp c' count (g m) index' ∧
      index'.val = index.val + k ∧ c'.bytes = c.bytes ∧ c'.Starts tail

theorem LoopRuns.nil {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)) :
    LoopRuns lp id [] 0 := by
  intro c tail m count index hc _
  exact ⟨c, index, rfl, rfl, rfl, by simpa using hc⟩

theorem LoopRuns.append {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {g1 g2 : M → M} {bs1 bs2 : List U8} {k1 k2 : Nat} (h1 : LoopRuns lp g1 bs1 k1) (h2 : LoopRuns lp g2 bs2 k2) :
    LoopRuns lp (g2 ∘ g1) (bs1 ++ bs2) (k1 + k2) := by
  intro c tail m count index hc hk
  obtain ⟨c1, i1, e1, hi1, hb1, hs1⟩ := h1 c (bs2 ++ tail) m count index (by simpa [List.append_assoc] using hc) (by omega)
  obtain ⟨c2, i2, e2, hi2, hb2, hs2⟩ := h2 c1 tail (g1 m) count i1 hs1 (by omega)
  exact ⟨c2, i2, e1.trans e2, by omega, hb2.trans hb1, hs2⟩

/-- One round of the loop reads one section. `hstep` is what the loop does when a section is still due. -/
theorem LoopRuns.of_sec {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {sec : codec.Cursor → M → Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × M)}
    (hstep : ∀ (c : codec.Cursor) (count : U8) (m : M) (index : U8) (c' : codec.Cursor) (m' : M),
      index.val < count.val → sec c m = ok (.Ok (), c', m') →
      ∃ i1 : U8, i1.val = index.val + 1 ∧ lp c count m index = lp c' count m' i1)
    {g : M → M} {bs : List U8} (h : SecReads sec g bs) : LoopRuns lp g bs 1 := by
  intro c tail m count index hc hk
  obtain ⟨c', e, hb, hs⟩ := h c tail m hc
  obtain ⟨i1, hi1, el⟩ := hstep c count m index c' (g m) (by omega) e
  exact ⟨c', i1, el, hi1, hb, hs⟩

/-- A sectioned decoder reads a section count and then sections that the loop gets through as the value. -/
theorem sectioned_reads {M : Type}
    {dec : codec.Cursor → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)} {d : M}
    (hdec : ∀ (c c1 : codec.Cursor) (count : U8), c.read_u8 = ok (.Ok count, c1) → dec c = lp c1 count d 0#u8)
    (hend : ∀ (c : codec.Cursor) (count : U8) (m : M) (index : U8), index.val = count.val →
      lp c count m index = ok (.Ok m, c))
    {g : M → M} {bs : List U8} {count : U8} (hruns : LoopRuns lp g bs count.val) :
    Reads dec (g d) (count :: bs) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := codec.Cursor.read_u8.reads count c (bs ++ tail) (by simpa using hc)
  obtain ⟨c2, i2, e2, hi2, hb2, hs2⟩ := hruns c1 tail d count 0#u8 hs1 (by simp)
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  rw [hdec c c1 count e1, e2, hend c2 count (g d) i2 (by simpa using hi2)]

/-- What a sectioned encoder has written so far: the placeholder count byte, then sections the loop gets through. -/
def SecAcc {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (g : M → M) (out o : alloc.vec.Vec U8) (count : U8) : Prop :=
  ∃ bs, o.val = out.val ++ 0#u8 :: bs ∧ LoopRuns lp g bs count.val

/-- What one section encoder wrote: nothing, or one section the loop reads. -/
def SecWrote {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (g : M → M) (out o : alloc.vec.Vec U8) (n : U8) : Prop :=
  ∃ bs, o.val = out.val ++ bs ∧ LoopRuns lp g bs n.val

theorem SecAcc.start {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    {out o : alloc.vec.Vec U8} (h : alloc.vec.Vec.push out 0#u8 = ok o) : SecAcc lp id out o 0#u8 :=
  ⟨[], by simp [alloc.vec.Vec.push_ok h], LoopRuns.nil lp⟩

theorem SecAcc.step {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {G g : M → M} {out o o' : alloc.vec.Vec U8} {count n count' : U8} (hacc : SecAcc lp G out o count)
    (hw : SecWrote lp g o o' n) (hadd : count + n = ok count') : SecAcc lp (g ∘ G) out o' count' := by
  obtain ⟨bs, e, hr⟩ := hacc
  obtain ⟨bs', e', hr'⟩ := hw
  have hc : count'.val = count.val + n.val := by
    have h := UScalar.add_equiv count n
    rw [hadd] at h
    simpa using h.2.1
  exact ⟨bs ++ bs', by simp [e', e], hc ▸ hr.append hr'⟩

/-- Once the count is stored over its placeholder, the bytes are the count and the sections. -/
theorem SecAcc.finish {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {G : M → M} {out o : alloc.vec.Vec U8} {count x : U8} {back : U8 → alloc.vec.Vec U8}
    (hacc : SecAcc lp G out o count)
    (hidx : alloc.vec.Vec.index_mut (core.slice.index.SliceIndexUsizeSlice U8) o (alloc.vec.Vec.len out) = ok (x, back)) :
    ∃ bs, (back count).val = out.val ++ count :: bs ∧ LoopRuns lp G bs count.val := by
  obtain ⟨bs, e, hr⟩ := hacc
  refine ⟨bs, ?_, hr⟩
  rw [alloc.vec.Vec.index_mut_slice_index] at hidx
  unfold alloc.vec.Vec.index_mut_usize at hidx
  obtain ⟨x', _, h⟩ := bind_ok_inv hidx
  simp only [Result.ok.injEq, Prod.mk.injEq] at h
  rw [← h.2]
  simp [e]

open Lean Meta Elab Tactic in
/-- From `hs : f value out = ok (Ok n, o)`, where `f` is a section encoder, adds `W`: what that section wrote. A section proved only for values its decoder returns takes that fact from the context. -/
elab "sec_have " hs:ident W:ident : tactic => withMainContext do
  let decl ← getLocalDeclFromUserName hs.getId
  let ty ← instantiateMVars decl.type
  let lhs := ty.appFn!.appArg!
  let .const f _ := lhs.getAppFn | throwError "sec_have: no section encoder in {ty}"
  let lem := mkIdent (f ++ `sec_wrote)
  evalTactic (← `(tactic| first
    | have $W := fun n hn => $lem _ _ _ $hs n hn
    | have $W := fun n hn => $lem _ _ (by assumption) _ $hs n hn))

open Lean in
/-- Takes a sectioned encoder's run apart one section at a time, keeping in `A` what the sections so far wrote, then stores the count and runs the decoder over the bytes. -/
syntax "sec_steps " ident ident ident ident ident : tactic
open Lean in
macro_rules
  | `(tactic| sec_steps $A $h $hdec $hend $value) =>
    `(tactic| first
      | (obtain ⟨⟨r, o⟩, hs, $h⟩ := bind_ok_inv $h
         cases r with
         | Err e =>
           simp only [uncurry_apply_pair, Result.ok.injEq] at $h:ident
           subst $h
           intro hh
           cases hh
         | Ok n =>
           simp only [uncurry_apply_pair] at $h:ident
           obtain ⟨cnt, hc, $h⟩ := bind_ok_inv $h
           sec_have hs W
           have $A := SecAcc.step $A (W n rfl) hc
           clear W hs hc
           sec_steps $A $h $hdec $hend $value)
      | (obtain ⟨⟨x, back⟩, hi, $h⟩ := bind_ok_inv $h
         simp only [uncurry_apply_pair, Result.ok.injEq] at $h:ident
         subst $h
         intro _
         obtain ⟨bs, e, hr⟩ := SecAcc.finish $A hi
         refine ⟨_ :: bs, e, ?_⟩
         have R := sectioned_reads $hdec $hend hr
         convert R using 1
         cases $value:ident
         simp))

open Lean Meta Elab Command in
/-- Proves `encode_x.wrote` for every sectioned message: a section-reading lemma and a section-writing lemma per section, what the decoder's loop does in one round and at its end, and then the message. -/
elab "prove_sectioned_round_trips" : command => do
  let env ← getEnv
  let encNs := `minga_wire.generated.encode
  let decNs := `minga_wire.generated.decode
  let tops := (env.constants.map₁.toList.filterMap fun (fn, _) =>
    if encNs.isPrefixOf fn && fn.getPrefix == encNs && fn.getString!.startsWith "encode_" &&
        env.contains (decNs ++ Name.mkSimple ("decode_" ++ (fn.getString!.drop 7).toString ++ "_section")) then some fn
    else none).toArray.qsort (fun a b => a.toString < b.toString)
  for top in tops do
    let msg := (top.getString!.drop 7).toString
    let D := decNs ++ Name.mkSimple ("decode_" ++ msg)
    let L := D.appendAfter "_loop"
    let LB := L ++ `body
    let SEC := D.appendAfter "_section"
    let some topVal := (env.find? top).bind (·.value?) | continue
    let some decVal := (env.find? D).bind (·.value?) | continue
    let some dflt := decVal.getUsedConstants.find? fun c => c.getString! == "default" && c.getPrefix.getString! == "CoreDefaultDefault"
      | throwError "{D}: no default"
    let id (n : Name) := mkIdent (`_root_ ++ n)
    let stepThm := D ++ `loop_step
    let endThm := D ++ `loop_end
    let decThm := D ++ `loop_start
    elabCommand (← `(command|
      set_option Elab.async false in
      theorem $(id stepThm) (c : codec.Cursor) (count : U8) (m : _) (index : U8) (c' : codec.Cursor) (m' : _)
          (hlt : index.val < count.val) (hsec : $(id SEC) c m = ok (.Ok (), c', m')) :
          ∃ i1 : U8, i1.val = index.val + 1 ∧ $(id L) c count m index = $(id L) c' count m' i1 := by
        obtain ⟨i1, ei, hi⟩ := spec_eq_ok (U8.add_spec (x := index) (y := 1#u8) (by scalar_tac))
        refine ⟨i1, by simpa using hi, ?_⟩
        have hlt' : index < count := by scalar_tac
        conv_lhs => rw [$(id L):ident, Aeneas.Std.loop]
        simp only [$(id LB):ident, hlt', hsec, ei, ↓reduceIte, bind_ok, uncurry_apply_pair]
        rfl))
    elabCommand (← `(command|
      set_option Elab.async false in
      theorem $(id endThm) (c : codec.Cursor) (count : U8) (m : _) (index : U8) (h : index.val = count.val) :
          $(id L) c count m index = ok (.Ok m, c) := by
        have hlt' : ¬ index < count := by scalar_tac
        rw [$(id L):ident, Aeneas.Std.loop]
        simp [$(id LB):ident, hlt']))
    let structName := dflt.getPrefix.getPrefix.getPrefix
    let nfields := (getStructureFields env structName).size
    let nones ← (List.replicate nfields ()).toArray.mapM fun _ => `(none)
    let dTerm ← `(⟨$nones,*⟩)
    let optDflt := mkIdent `core.option.Option.Insts.CoreDefaultDefault.default
    elabCommand (← `(command|
      set_option Elab.async false in
      theorem $(id decThm) (c c1 : codec.Cursor) (count : U8) (h : c.read_u8 = ok (.Ok count, c1)) :
          $(id D) c = $(id L) c1 count ($dTerm : $(id structName)) 0#u8 := by
        unfold $(id D)
        simp [h, $(id dflt):ident, $optDflt:ident]))
    let secs := (topVal.getUsedConstants.filter fun c =>
      encNs.isPrefixOf c && c.getString!.endsWith "_section").qsort (fun a b => a.toString < b.toString)
    let mut cond : Array (Name × Name) := #[]
    for esec in secs do
      let field := ((esec.getString!.drop ("encode_".length + msg.length + 1)).dropEnd "_section".length).toString
      let B := encNs ++ Name.mkSimple ("encode_" ++ msg ++ "_" ++ field)
      let DB := decNs ++ Name.mkSimple ("decode_" ++ msg ++ "_" ++ field)
      let some secVal := (env.find? esec).bind (·.value?) | throwError "{esec}: no body"
      let some pushApp := secVal.find? fun e => e.isAppOfArity ``Aeneas.Std.alloc.vec.Vec.push 3
        | throwError "{esec}: no section id"
      let idLit ← liftTermElabM (PrettyPrinter.delab pushApp.appArg!)
      let wide := secVal.getUsedConstants.contains `minga_wire.codec.patch_len32
      let f := mkIdent (Name.mkSimple field)
      let readsThm := esec ++ `sec_reads
      let wroteThm := esec ++ `sec_wrote
      if wide then
        elabCommand (← `(command|
          set_option Elab.async false in
          theorem $(id readsThm) (v : _) (S : List U8) (hS : Section32 $idLit (Reads $(id DB) v) S) :
              SecReads $(id SEC) (fun m => { m with $f:ident := some v }) S := by
            intro c tail m hc
            obtain ⟨n, x0, x1, x2, x3, bs, h0, h1, h2, h3, hn, hSe, hP⟩ := hS
            subst hSe
            obtain ⟨w, c', e, hb, hs, hw⟩ :=
              framing.next_section.reads32 $idLit n x0 x1 x2 x3 h0 h1 h2 h3 bs tail hn c (by simpa using hc)
            obtain ⟨w', ew, hbw, hsw⟩ := hP w [] (by simpa using hw)
            refine ⟨c', ?_, hb, hs⟩
            unfold $(id SEC)
            have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
            simp [e, ew, hend]
            rfl))
      else
        elabCommand (← `(command|
          set_option Elab.async false in
          theorem $(id readsThm) (v : _) (S : List U8) (hS : Section16 $idLit (Reads $(id DB) v) S) :
              SecReads $(id SEC) (fun m => { m with $f:ident := some v }) S := by
            intro c tail m hc
            obtain ⟨n, hi, lo, bs, hhi, hlo, hn, hSe, hP⟩ := hS
            subst hSe
            obtain ⟨w, c', e, hb, hs, hw⟩ :=
              framing.next_section.reads16 $idLit n hi lo hhi hlo bs tail hn c (by simpa using hc)
            obtain ⟨w', ew, hbw, hsw⟩ := hP w [] (by simpa using hw)
            refine ⟨c', ?_, hb, hs⟩
            unfold $(id SEC)
            have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
            simp [e, ew, hend]
            rfl))
      let ws := mkIdent (if wide then ``minga_wire.writeSection32.wrote else ``minga_wire.writeSection16.wrote)
      let secPred := mkIdent (if wide then ``minga_wire.Section32 else ``minga_wire.Section16)
      let someCase ← `(tactic| (
        refine Returns.mono (?_ : Returns _ (fun p => ∀ n, p.1 = .Ok n → n = 1#u8 ∧
          Wrote out p.2 ($secPred $idLit (Reads $(id DB) v)))) ?_
        · first
          | exact $ws:ident (id := $idLit) (enc := $(id B) (alloc.vec.Vec.deref v)) (P := Reads $(id DB) v)
              (fun o => by wrote_lemma) out
          | exact $ws:ident (id := $idLit) (enc := $(id B) v) (P := Reads $(id DB) v) (fun o => by wrote_lemma) out
        · rintro p hp n hn
          obtain ⟨hn1, S, e, hS⟩ := hp n hn
          subst hn1
          exact ⟨S, e, LoopRuns.of_sec $(id stepThm) ($(id readsThm) v S hS)⟩))
      let noneCase ← `(tactic| (
        intro y h
        unfold $(id esec) at h
        simp only [Result.ok.injEq] at h
        subst h
        intro n hn
        simp only [core.result.Result.Ok.injEq] at hn
        subst hn
        exact ⟨[], by simp, LoopRuns.nil _⟩))
      let saved ← get
      elabCommand (← `(command|
        set_option Elab.async false in
        theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8) :
            Returns ($(id esec) value out) (fun p => ∀ n, p.1 = .Ok n →
              SecWrote $(id L) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
          cases value with
          | none => $noneCase:tactic
          | some v => $someCase:tactic))
      if ((← get).messages.toList.filter (·.severity == .error)).length > (saved.messages.toList.filter (·.severity == .error)).length then
        let firstTry := (← get).messages
        set saved
        cond := cond.push (Name.mkSimple field, DB)
        elabCommand (← `(command|
          set_option Elab.async false in
          theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8)
              (hprod : ∀ v, value = some v → Produced $(id DB) v) :
              Returns ($(id esec) value out) (fun p => ∀ n, p.1 = .Ok n →
                SecWrote $(id L) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
            cases value with
            | none => $noneCase:tactic
            | some v =>
              obtain ⟨c0, c0', hp0⟩ := hprod v rfl
              $someCase:tactic))
        if ((← get).messages.toList.filter (·.severity == .error)).length > (saved.messages.toList.filter (·.severity == .error)).length then
          for m in firstTry.toList.drop saved.messages.toList.length do logMessage m
    let saved ← get
    elabCommand (← `(command|
      set_option Elab.async false in
      set_option maxRecDepth 8192 in
      theorem $(id (top ++ `wrote)) (value : _) (out : alloc.vec.Vec U8) :
          Returns ($(id top) value out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $(id D) value)) := by
        intro y h
        unfold $(id top) at h
        obtain ⟨out1, h0, h⟩ := bind_ok_inv h
        have A := SecAcc.start $(id L) h0
        sec_steps A h $(id decThm) $(id endThm) value))
    if ((← get).messages.toList.filter (·.severity == .error)).length > (saved.messages.toList.filter (·.severity == .error)).length then
      set saved
      let mut haves : Array (TSyntax `tactic) := #[]
      for (field, DB) in cond do
        let f := mkIdent field
        let prodThm := D ++ (`produced).appendAfter ("_" ++ field.toString)
        elabCommand (← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $(id prodThm) {value : _} (hp : Produced $(id D) value) :
              ∀ v, value.$f = some v → Produced $(id DB) v := by
            have hsec : ∀ (c c' : codec.Cursor) (m m' : $(id structName)) (r : _),
                (∀ v, m.$f = some v → Produced $(id DB) v) → $(id SEC) c m = ok (r, c', m') →
                ∀ v, m'.$f = some v → Produced $(id DB) v := by
              intro c c' m m' r hinv hs
              unfold $(id SEC) at hs
              obtain ⟨⟨r0, c1⟩, hn, hs⟩ := bind_ok_inv hs
              cases r0 with
              | Err e =>
                simp only [uncurry_apply_pair, Result.ok.injEq, Prod.mk.injEq] at hs
                obtain ⟨-, -, hm⟩ := hs
                subst hm
                exact hinv
              | Ok p =>
                obtain ⟨sid, w⟩ := p
                simp only [uncurry_apply_pair] at hs
                split at hs
                all_goals first
                  | (obtain ⟨⟨r1, w'⟩, hd, hs⟩ := bind_ok_inv hs
                     cases r1 <;> simp only [uncurry_apply_pair] at hs <;> (try split at hs) <;>
                       simp only [Result.ok.injEq, Prod.mk.injEq] at hs <;> obtain ⟨-, -, hm⟩ := hs <;> subst hm <;>
                       intro v0 hv0 <;> first
                         | exact hinv v0 hv0
                         | (simp only [Option.some.injEq] at hv0; subst hv0; exact ⟨_, _, hd⟩))
                  | ((try split at hs) <;> simp only [Result.ok.injEq, Prod.mk.injEq] at hs <;>
                       obtain ⟨-, -, hm⟩ := hs <;> subst hm <;> exact hinv)
            obtain ⟨c, c', h⟩ := hp
            unfold $(id D) at h
            obtain ⟨⟨r, c1⟩, h1, h⟩ := bind_ok_inv h
            cases r with
            | Err e => simp at h
            | Ok count =>
              simp [$(id dflt):ident, $optDflt:ident] at h
              unfold $(id L) at h
              have key := Returns.loop (fun (p : codec.Cursor × $(id structName) × U8) => count.val - p.2.2.val)
                (fun p => ∀ v, p.2.1.$f = some v → Produced $(id DB) v)
                (fun (y : core.result.Result $(id structName) codec.ErrorKind × codec.Cursor) =>
                  ∀ m, y.1 = .Ok m → ∀ v, m.$f = some v → Produced $(id DB) v)
                (fun x => $(id LB) count x.1 x.2.1 x.2.2) ?_ (c1, ($dTerm : $(id structName)), 0#u8)
                (by intro v hv; cases hv) _ h
              · exact key value rfl
              · rintro ⟨c, m, i⟩ hinv r hr
                simp only at hr hinv
                unfold $(id LB) at hr
                split at hr
                · rename_i hlt
                  obtain ⟨⟨r1, c2, m1⟩, hs, hr⟩ := bind_ok_inv hr
                  simp only [uncurry_apply_pair] at hr
                  cases r1 with
                  | Ok u =>
                    simp only at hr
                    obtain ⟨i1, hi, hr⟩ := bind_ok_inv hr
                    rw [Result.ok.injEq] at hr
                    subst hr
                    have hi' := UScalar.add_equiv i 1#u8
                    rw [hi] at hi'
                    simp at hi'
                    exact ⟨hsec c c2 m m1 _ hinv hs, by scalar_tac⟩
                  | Err e =>
                    simp only at hr
                    rw [Result.ok.injEq] at hr
                    subst hr
                    simp
                · rw [Result.ok.injEq] at hr
                  subst hr
                  simp only
                  intro m' hm'
                  cases hm'
                  exact hinv))
        haves := haves.push (← `(tactic| have := $(id prodThm) hp))
      elabCommand (← `(command|
        set_option Elab.async false in
        set_option maxRecDepth 8192 in
        theorem $(id (top ++ `wrote)) (value : _) (out : alloc.vec.Vec U8) (hp : Produced $(id D) value) :
            Returns ($(id top) value out) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $(id D) value)) := by
          $[$haves:tactic]*
          intro y h
          unfold $(id top) at h
          obtain ⟨out1, h0, h⟩ := bind_ok_inv h
          have A := SecAcc.start $(id L) h0
          sec_steps A h $(id decThm) $(id endThm) value))
    if (← getEnv).contains (top ++ `wrote) then
      let extra := (← liftCoreM (collectAxioms (top ++ `wrote))).filter (!MingaProofs.standardAxioms.contains ·)
      unless extra.isEmpty do logError m!"{top ++ `wrote} depends on {extra}"
      logInfo m!"{top}: round trip proved over {secs.size} sections{if cond.isEmpty then m!"" else m!", for values the decoder can return (sections {cond.map (·.1)})"}"
    else logError m!"{top}: no round trip proved"

prove_sectioned_round_trips

end minga_wire
