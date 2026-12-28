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
def readArrayIntoBody {T : Type}
    (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (count : Usize) (cursor : codec.Cursor) (items : alloc.vec.Vec T) (index : Usize) :
    Result (ControlFlow (codec.Cursor × alloc.vec.Vec T × Usize)
      (core.result.Result Unit codec.ErrorKind × codec.Cursor × alloc.vec.Vec T)) := do
  if index < count then
    let (r, cursor1) ← dec cursor
    match r with
    | .Ok v =>
      let items1 ← alloc.vec.Vec.push items v
      let index1 ← index + 1#usize
      ok (ControlFlow.cont (cursor1, items1, index1))
    | .Err e => ok (ControlFlow.done (.Err e, cursor1, items))
  else ok (ControlFlow.done (.Ok (), cursor, items))

def readArrayIntoLoop {T : Type}
    (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (cursor : codec.Cursor) (items : alloc.vec.Vec T) (count index : Usize) :
    Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × alloc.vec.Vec T) :=
  loop (fun x => readArrayIntoBody dec count x.1 x.2.1 x.2.2)
    (cursor, items, index)

/-- Every element of a vector extended by `readArrayIntoLoop` satisfies `Produced dec` when the initial vector did. -/
theorem readArrayIntoLoop.produced {T : Type}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {c : codec.Cursor} {items : alloc.vec.Vec T} {count index : Usize}
    (hinv : ∀ e ∈ items.val, Produced dec e)
    {r : core.result.Result Unit codec.ErrorKind} {c' : codec.Cursor} {items' : alloc.vec.Vec T}
    (h : readArrayIntoLoop dec c items count index = ok (r, c', items')) :
    ∀ e ∈ items'.val, Produced dec e := by
  unfold readArrayIntoLoop at h
  have key := Returns.loop (fun (p : codec.Cursor × alloc.vec.Vec T × Usize) => count.val - p.2.2.val)
    (fun p => ∀ e ∈ p.2.1.val, Produced dec e)
    (fun (y : core.result.Result Unit codec.ErrorKind × codec.Cursor × alloc.vec.Vec T) =>
      ∀ e ∈ y.2.2.val, Produced dec e)
    (fun x => readArrayIntoBody dec count x.1 x.2.1 x.2.2) ?_ (c, items, index) hinv _ h
  · exact key
  · rintro ⟨c, items, i⟩ hinv r' hr
    simp only at hr hinv
    unfold readArrayIntoBody at hr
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
        have hi' := UScalar.add_equiv i 1#usize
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
        exact hinv
    · rw [Result.ok.injEq] at hr
      subst hr
      exact hinv

/-- The append reader has the same count and window check as the fresh reader,
    and additionally checks that the existing vector can hold the new elements. -/
def readArrayInto {T : Type} {ty : UScalarTy}
    (rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor))
    (dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor))
    (K : Usize) (c : codec.Cursor) (items : alloc.vec.Vec T) :
    Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × alloc.vec.Vec T) := do
  let (r, c1) ← rc c
  match r with
  | .Err e => ok (.Err e, c1, items)
  | .Ok n =>
    let count ← lift (UScalar.cast .Usize n)
    let rem ← codec.Cursor.remaining c1
    let cap ← rem / K
    if count > cap then
      ok (.Err .CountExceedsWindow, c1, items)
    else
      let space ← core.num.Usize.MAX - alloc.vec.Vec.len items
      if count > space then ok (.Err .CountExceedsWindow, c1, items)
      else readArrayIntoLoop dec c1 items count 0#usize

/-- A successful fresh array loop identifies the new entries, independently of
    the destination. The append loop reads the same entries up to the same cursor. -/
theorem readArrayLoop.appends {T : Type}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {count index : Usize} {c c' : codec.Cursor} {items v : alloc.vec.Vec T}
    (h : readArrayLoop dec c count items index = ok (.Ok v, c')) :
    ∃ xs : List T, xs.length = count.val - index.val ∧ v.val = items.val ++ xs ∧
      ∀ dst : alloc.vec.Vec T, dst.length + xs.length ≤ Usize.max →
        ∃ dst', readArrayIntoLoop dec c dst count index = ok (.Ok (), c', dst') ∧
          dst'.val = dst.val ++ xs := by
  induction hn : count.val - index.val using Nat.strong_induction_on generalizing c items index with
  | _ n ih =>
    rw [readArrayLoop, Aeneas.Std.loop] at h
    by_cases hlt : index < count
    · simp only [readArrayBody, hlt, ↓reduceIte, Aeneas.Std.bind_assoc] at h
      obtain ⟨⟨r, c1⟩, hd, h⟩ := bind_ok_inv h
      simp only [uncurry_apply_pair] at h
      cases r with
      | Err _ => simp at h
      | Ok x =>
        simp only [Aeneas.Std.bind_assoc] at h
        obtain ⟨items1, hp, h⟩ := bind_ok_inv h
        obtain ⟨i1, hi, h⟩ := bind_ok_inv h
        simp only [bind_ok] at h
        have hi' := UScalar.add_equiv index 1#usize
        rw [hi] at hi'
        have hlt' : index.val < count.val := by scalar_tac
        have hnext : i1.val = index.val + 1 := by simpa using hi'.2.1
        obtain ⟨xs, hxs, hv, ha⟩ := ih _ (by omega) (c := c1) (items := items1) (index := i1) h rfl
        refine ⟨x :: xs, by simp; omega, by simp [hv, alloc.vec.Vec.push_ok' hp], ?_⟩
        intro dst hfit
        rw [List.length_cons] at hfit
        have hpush : dst.length + 1 ≤ Usize.max := by omega
        obtain ⟨dst1, hpd, hvd⟩ := spec_eq_ok (alloc.vec.Vec.push_spec dst x hpush)
        have hlen : dst1.length = dst.length + 1 := by
          simp [alloc.vec.Vec.length, hvd]
        obtain ⟨dst', hrun, hval⟩ := ha dst1 (by omega)
        refine ⟨dst', ?_, by simp [hval, hvd]⟩
        rw [readArrayIntoLoop, Aeneas.Std.loop]
        simp only [readArrayIntoBody, hlt, hd, bind_ok, uncurry_apply_pair, hpd, hi, ↓reduceIte]
        exact hrun
    · have hle : count.val ≤ index.val := by scalar_tac
      simp only [readArrayBody, hlt, ↓reduceIte, bind_ok, Result.ok.injEq, Prod.mk.injEq,
        core.result.Result.Ok.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      refine ⟨[], by simp; omega, by simp, ?_⟩
      intro dst _
      exact ⟨dst, by rw [readArrayIntoLoop, Aeneas.Std.loop]; simp [readArrayIntoBody, hlt], by simp⟩

theorem readArrayInto.appends {T : Type} {ty : UScalarTy}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize}
    {c c' : codec.Cursor} {v dst : alloc.vec.Vec T}
    (h : readArray rc (readArrayLoop dec) K c = ok (.Ok v, c'))
    (hfit : dst.length + v.length ≤ Usize.max) :
    ∃ dst', readArrayInto rc dec K c dst = ok (.Ok (), c', dst') ∧
      dst'.val = dst.val ++ v.val := by
  unfold readArray at h
  obtain ⟨⟨r, c1⟩, hr, h⟩ := bind_ok_inv h
  cases r with
  | Err _ => simp at h
  | Ok n =>
    simp only [uncurry_apply_pair] at h
    obtain ⟨count, hc, h⟩ := bind_ok_inv h
    obtain ⟨rem, hm, h⟩ := bind_ok_inv h
    obtain ⟨cap, hd, h⟩ := bind_ok_inv h
    split at h
    · simp at h
    · rename_i hcap
      obtain ⟨xs, hxs, hv, happ⟩ := readArrayLoop.appends h
      simp [alloc.vec.Vec.new] at hv
      have hcount : v.length = count.val := by simpa [alloc.vec.Vec.length, hv] using hxs
      obtain ⟨space, hs, hspace⟩ := spec_eq_ok (Usize.sub_spec
        (x := core.num.Usize.MAX) (y := alloc.vec.Vec.len dst) (by scalar_tac))
      have hspace' : ¬ count > space := by scalar_tac
      obtain ⟨dst', hrun, hval⟩ := happ dst (by simpa [alloc.vec.Vec.length, hv] using hfit)
      refine ⟨dst', ?_, by simpa [hv] using hval⟩
      simp only [readArrayInto, hr, hc, hm, hd, hcap, hs, hspace', hrun, bind_ok, uncurry_apply_pair, ↓reduceIte]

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

theorem readArray.produced_of {T : Type} {ty : UScalarTy}
    {rc : codec.Cursor → Result (core.result.Result (UScalar ty) codec.ErrorKind × codec.Cursor)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)}
    {rd : codec.Cursor → Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    {lp : codec.Cursor → Usize → alloc.vec.Vec T → Usize →
      Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    {K : Usize} (hlp : lp = readArrayLoop dec) (hrd : rd = readArray rc lp K)
    {v : alloc.vec.Vec T} (h : Produced rd v) : ∀ e ∈ v.val, Produced dec e := by
  subst hlp hrd
  exact readArray.produced h

theorem writeArray.wrote_elems_of {T : Type} {ty : UScalarTy}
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
    (out : alloc.vec.Vec U8) (v : alloc.vec.Vec T) (hQ : ∀ e ∈ v.val, Produced dec e → Q e)
    (hp : ∀ e ∈ v.val, Produced dec e) :
    Returns (wr out (alloc.vec.Vec.deref v)) (fun p => p.1 = .Ok () → Wrote out p.2 (Reads rd v)) := by
  subst hlp hrd hwr
  exact writeArray.wrote hK (Reads.min_len K hKL htotal) hcast hwc henc out v (fun e he => hQ e he (hp e he))

open Lean in
/-- Proves a translated array writer and reader are the general ones, then applies `writeArray.wrote_elems_of`. -/
syntax "array_round_trip_elems " ident ident ident ident ident ident ident ident ident ident : tactic
open Lean in
macro_rules
  | `(tactic| array_round_trip_elems $wr $wrLoop $wrBody $rd $rdLoop $rdBody $enc $dec $rc $wc) =>
    `(tactic| (
      apply writeArray.wrote_elems_of (htotal := $(mkIdent (dec.getId ++ `total))) (rc := $rc) (wc := $wc) (lp := $rdLoop)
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
section RoundTripElab
open Lean Meta Elab Command

/-- Returns whether `fn` is an unproven non-sectioned encoder or array writer with a matching decoder. -/
meta def eligibleRoundTripTarget (env : Environment) (fn : Name) : Bool :=
  if env.contains (fn ++ `wrote) then false
  else
    let last := fn.getString!
    if last.startsWith "write_array_" && !last.endsWith "_loop" then
      let rd := `minga_wire.generated.decode ++ Name.mkSimple ("read" ++ (last.drop 5).toString)
      env.contains rd
    else if last.startsWith "encode_" then
      let dec := `minga_wire.generated.decode ++ Name.mkSimple ("decode_" ++ (last.drop 7).toString)
      env.contains dec && !env.contains (dec.appendAfter "_section")
    else false

/-- Proves `f.wrote` for selected generated encoders and array writers. Encoders are taken callee first, so shared callees must be proved before independent shards. Fails, with the reason, for a pair it cannot prove unless named in `known`. -/
meta def proveRoundTrips (filter? : Option (Name → Bool)) (shard? : Option (Nat × Nat))
    (known : Array Ident) (checkStale : Bool := true) : CommandElabM Unit := do
  let allFns ← liftTermElabM (MingaProofs.translatedFunctions `minga_wire.generated.encode)
  let env ← getEnv
  let mut targets : Array Name := #[]
  for fn in allFns do
    if !eligibleRoundTripTarget env fn then continue
    if let some pred := filter? then
      unless pred fn do continue
    targets := targets.push fn
  let fns ← match shard? with
    | none => pure targets
    | some (shardPart, shardTotal) =>
      if shardTotal == 0 || shardPart == 0 || shardPart > shardTotal then
        throwError m!"invalid shard {shardPart}/{shardTotal}, expected 1 ≤ part ≤ total"
      else
        let mut out : Array Name := #[]
        for h : idx in [0:targets.size] do
          if idx % shardTotal == shardPart - 1 then
            out := out.push targets[idx]
        pure out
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
    let mut elemsCmds : Array Syntax := #[]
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
      let rdLoopId := mkIdent (`_root_ ++ rd.appendAfter "_loop")
      let rdBodyId := mkIdent (`_root_ ++ rdBody)
      let rdId := mkIdent (`_root_ ++ rd)
      let decId := mkIdent (`_root_ ++ dec)
      let rcId := mkIdent rc
      let artElems ← `(tactic|
          array_round_trip_elems $f $(mkIdent (`_root_ ++ fn.appendAfter "_loop")) $(mkIdent (`_root_ ++ wrBody))
            $rdId $rdLoopId $rdBodyId
            $(mkIdent (`_root_ ++ enc)) $decId $rcId $(mkIdent wc))
      elemsCmds := #[
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $(mkIdent (`_root_ ++ fn ++ `wrote_elems)) (out : alloc.vec.Vec U8) (v : alloc.vec.Vec _)
              (hp : ∀ e ∈ v.val, Produced $decId e) :
              Returns ($f out (alloc.vec.Vec.deref v))
                (fun p => p.1 = .Ok () → Wrote out p.2 (Reads $rdId v)) := by
            $artElems:tactic
            case Q => exact Produced $decId
            case henc => exact fun v hv out => $encW v out hv
            case hQ => exact fun _ _ h => h
            case hp => exact hp),
        ← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $(mkIdent (`_root_ ++ rd ++ `produced)) {v : alloc.vec.Vec _}
              (h : Produced $rdId v) : ∀ e ∈ v.val, Produced $decId e := by
            apply readArray.produced_of (rc := $rcId) (dec := $decId) (rd := $rdId) (lp := $rdLoopId)
            case hlp =>
              funext c count items index
              unfold $rdLoopId readArrayLoop
              congr 1
              funext ⟨a, b, i⟩
              show $rdBodyId count a b i = readArrayBody _ count a b i
              unfold $rdBodyId readArrayBody
              split
              · congr 1
                funext ⟨r, c1⟩
                cases r <;> rfl
              · rfl
            case hrd =>
              funext c
              unfold $rdId readArray
              congr 1
              funext ⟨r, c1⟩
              cases r <;> rfl
            exact h)]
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
        for elemsCmd in elemsCmds do
          elabCommand elemsCmd
    else
      set saved
      failed := failed.push fn
      reasons := reasons.push m!"{fn}: {why}"
  let short (n : Name) : Name := n.replacePrefix `minga_wire.generated.encode .anonymous
  let known := known.map (·.getId)
  let surprises := (failed.zip reasons).filter fun (fn, _) => !known.contains (short fn)
  unless surprises.isEmpty do
    logError m!"no round trip could be proved for: {MessageData.joinSep (surprises.map (·.2)).toList "\n"}"
  if checkStale then
    let stale := known.filter fun k => !failed.any (short · == k)
    unless stale.isEmpty do
      logError m!"listed as having no round trip, but proved or not an encoder: {stale}"
  logInfo m!"round trips proved for {proved} encoders and array writers; for values a decoder can return only: {conditional.map short}; not proved, as listed: {failed.map short}"

/-- `prove_round_trips_shared` proves `f.wrote` for every encoder or array writer called by another function under `minga_wire.generated.encode`, preparing a shared base for parallel shards. -/
elab "prove_round_trips_shared" : command => do
  let shared ← liftTermElabM (MingaProofs.sharedFunctions `minga_wire.generated.encode)
  proveRoundTrips (some shared.contains) none #[]

/-- `prove_round_trips_shard part total except known...` proves shard `part` of `total` (1-indexed) of the remaining non-sectioned encoders and array writers under `minga_wire.generated.encode`. -/
elab "prove_round_trips_shard " part:num total:num " except " known:ident* : command => do
  proveRoundTrips none (some (part.getNat, total.getNat)) known (checkStale := false)

/-- `audit_round_trips except known...` requires a `f.wrote` theorem on the standard axioms for every translated generated encoder. Internal section writers and counted-array writers are audited individually when they have a matching reader. An entry in `known` must name a live target without a proof. -/
elab "audit_round_trips" " except " known:ident* : command => do
  let allFns ← liftTermElabM (MingaProofs.translatedFunctions `minga_wire.generated.encode)
  let env ← getEnv
  let known := known.map (·.getId)
  let short (n : Name) : Name := n.replacePrefix `minga_wire.generated.encode .anonymous
  let mut applicable : Array Name := #[]
  let mut covered : Array Name := #[]
  let mut missing : Array Name := #[]
  for fn in allFns do
    let last := fn.getString!
    let needsProof :=
      if last.startsWith "write_array_" && !last.endsWith "_loop" then
        let rd := `minga_wire.generated.decode ++ Name.mkSimple ("read" ++ (last.drop 5).toString)
        env.contains rd
      else if last.startsWith "encode_" then
        -- A section emitter without a matching body reader is covered by the enclosing message theorem.
        !last.endsWith "_section" ||
          env.contains (`minga_wire.generated.decode ++ Name.mkSimple ("decode_" ++ (last.drop 7).toString))
      else false
    unless needsProof do continue
    applicable := applicable.push fn
    let thm := fn ++ `wrote
    if env.contains thm then
      covered := covered.push fn
      let extra := (← liftCoreM (collectAxioms thm)).filter (!MingaProofs.standardAxioms.contains ·)
      unless extra.isEmpty do logError m!"{thm} depends on {extra}"
    else if !known.contains (short fn) then
      missing := missing.push fn
  let stale := known.filter fun k => covered.any (short · == k) || !applicable.any (short · == k)
  unless missing.isEmpty do
    logError m!"no round-trip theorem proved for: {missing.map short}"
  unless stale.isEmpty do
    logError m!"listed as having no round trip, but proved or not an encoder: {stale}"
  logInfo m!"round trips verified for {covered.size} encoders and array writers across shards"

end RoundTripElab

prove_enum_round_trips
prove_round_trips_shared

end minga_wire

