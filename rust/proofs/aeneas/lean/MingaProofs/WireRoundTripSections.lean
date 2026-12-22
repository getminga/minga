module
public import MingaProofs.WireRoundTripBase
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unreachableTactic false

namespace minga_wire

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
def writeSection16Returning {α : Type} (id : U8)
    (enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (out : alloc.vec.Vec U8) (answer : α) : Result (core.result.Result α codec.TooLarge × alloc.vec.Vec U8) := do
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
      ok (core.result.Result.Ok answer, out4)
    | core.result.Result.Err e =>
      let out4 := deref_mut_back s3
      ok (core.result.Result.Err e, out4)
  | core.result.Result.Err e => ok (core.result.Result.Err e, out3)

def writeSection16 (id : U8)
    (enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (out : alloc.vec.Vec U8) : Result (core.result.Result U8 codec.TooLarge × alloc.vec.Vec U8) :=
  writeSection16Returning id enc out 1#u8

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

theorem writeSection16Returning.wrote {α : Type} {id : U8}
    {enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)} {P : List U8 → Prop}
    (henc : ∀ o, Returns (enc o) (fun p => p.1 = .Ok () → Wrote o p.2 P))
    (out : alloc.vec.Vec U8) (answer : α) :
    Returns (writeSection16Returning id enc out answer) (fun p => ∀ n, p.1 = .Ok n →
      n = answer ∧ Wrote out p.2 (Section16 id P)) := by
  intro y h
  unfold writeSection16Returning at h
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

theorem writeSection16.wrote {id : U8}
    {enc : alloc.vec.Vec U8 → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)} {P : List U8 → Prop}
    (henc : ∀ o, Returns (enc o) (fun p => p.1 = .Ok () → Wrote o p.2 P)) (out : alloc.vec.Vec U8) :
    Returns (writeSection16 id enc out) (fun p => ∀ n, p.1 = .Ok n → n = 1#u8 ∧ Wrote out p.2 (Section16 id P)) :=
  writeSection16Returning.wrote henc out 1#u8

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

/-- A section decoder `sec` reads the bytes `bs` as one section and changes a message satisfying `P` by `g`. -/
def SecReads {M : Type} (sec : codec.Cursor → M → Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × M))
    (P : M → Prop) (g : M → M) (bs : List U8) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8) (m : M), P m → c.Starts (bs ++ tail) →
    ∃ c', sec c m = ok (.Ok (), c', g m) ∧ c'.bytes = c.bytes ∧ c'.Starts tail

/-- The section loop `lp`, started at the bytes `bs` on a message satisfying `P` with at least `k` sections still to read, gets past `bs` in `k` rounds and has changed the message by `g`. -/
def LoopRuns {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (P : M → Prop) (g : M → M) (bs : List U8) (k : Nat) : Prop :=
  ∀ (c : codec.Cursor) (tail : List U8) (m : M) (count index : U8), P m → c.Starts (bs ++ tail) →
    index.val + k ≤ count.val →
    ∃ (c' : codec.Cursor) (index' : U8), lp c count m index = lp c' count (g m) index' ∧
      index'.val = index.val + k ∧ c'.bytes = c.bytes ∧ c'.Starts tail

theorem LoopRuns.nil {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (P : M → Prop) :
    LoopRuns lp P id [] 0 := by
  intro c tail m count index _ hc _
  exact ⟨c, index, rfl, rfl, rfl, by simpa using hc⟩

theorem LoopRuns.append {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {P P1 P2 : M → Prop} {g1 g2 : M → M} {bs1 bs2 : List U8} {k1 k2 : Nat}
    (hp1 : ∀ m, P m → P1 m) (hp2 : ∀ m, P m → P2 (g1 m))
    (h1 : LoopRuns lp P1 g1 bs1 k1) (h2 : LoopRuns lp P2 g2 bs2 k2) :
    LoopRuns lp P (g2 ∘ g1) (bs1 ++ bs2) (k1 + k2) := by
  intro c tail m count index hm hc hk
  obtain ⟨c1, i1, e1, hi1, hb1, hs1⟩ := h1 c (bs2 ++ tail) m count index (hp1 m hm) (by simpa [List.append_assoc] using hc) (by omega)
  obtain ⟨c2, i2, e2, hi2, hb2, hs2⟩ := h2 c1 tail (g1 m) count i1 (hp2 m hm) hs1 (by omega)
  exact ⟨c2, i2, e1.trans e2, by omega, hb2.trans hb1, hs2⟩

/-- One round of the loop reads one section. `hstep` is what the loop does when a section is still due. -/
theorem LoopRuns.of_sec {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {sec : codec.Cursor → M → Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × M)}
    (hstep : ∀ (c : codec.Cursor) (count : U8) (m : M) (index : U8) (c' : codec.Cursor) (m' : M),
      index.val < count.val → sec c m = ok (.Ok (), c', m') →
      ∃ i1 : U8, i1.val = index.val + 1 ∧ lp c count m index = lp c' count m' i1)
    {P : M → Prop} {g : M → M} {bs : List U8} (h : SecReads sec P g bs) : LoopRuns lp P g bs 1 := by
  intro c tail m count index hm hc hk
  obtain ⟨c', e, hb, hs⟩ := h c tail m hm hc
  obtain ⟨i1, hi1, el⟩ := hstep c count m index c' (g m) (by omega) e
  exact ⟨c', i1, el, hi1, hb, hs⟩

/-- A sectioned decoder reads a section count and then sections that the loop gets through as the value. -/
theorem sectioned_reads {M : Type}
    {dec : codec.Cursor → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)} {d : M}
    (hdec : ∀ (c c1 : codec.Cursor) (count : U8), c.read_u8 = ok (.Ok count, c1) → dec c = lp c1 count d 0#u8)
    (hend : ∀ (c : codec.Cursor) (count : U8) (m : M) (index : U8), index.val = count.val →
      lp c count m index = ok (.Ok m, c))
    {g : M → M} {bs : List U8} {count : U8} (hruns : LoopRuns lp (fun m => m = d) g bs count.val) :
    Reads dec (g d) (count :: bs) := by
  intro c tail hc
  obtain ⟨c1, e1, hb1, hs1⟩ := codec.Cursor.read_u8.reads count c (bs ++ tail) (by simpa using hc)
  obtain ⟨c2, i2, e2, hi2, hb2, hs2⟩ := hruns c1 tail d count 0#u8 rfl hs1 (by simp)
  refine ⟨c2, ?_, hb2.trans hb1, hs2⟩
  rw [hdec c c1 count e1, e2, hend c2 count (g d) i2 (by simpa using hi2)]

/-- What a sectioned encoder has written so far: the placeholder count byte, then sections the loop gets through from initial message `d`. -/
def SecAcc {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (d : M) (g : M → M) (out o : alloc.vec.Vec U8) (count : U8) : Prop :=
  ∃ bs, o.val = out.val ++ 0#u8 :: bs ∧ LoopRuns lp (fun m => m = d) g bs count.val

/-- The sections an encoder wrote, if any, and what the decoder's loop does with them. -/
def SecWrote {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (P : M → Prop) (g : M → M) (out o : alloc.vec.Vec U8) (n : U8) : Prop :=
  ∃ bs, o.val = out.val ++ bs ∧ LoopRuns lp P g bs n.val

theorem LoopRuns.congr {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {P : M → Prop} {g g' : M → M} {bs : List U8} {n : Nat}
    (h : LoopRuns lp P g bs n) (he : ∀ m, P m → g m = g' m) : LoopRuns lp P g' bs n := by
  intro c tail m count index hm hc hn
  simpa only [he m hm] using h c tail m count index hm hc hn

/-- The destination after reading array entries up to `i`. An empty prefix is
    different from an absent field: the first section installs `some` even for
    an empty array. -/
def chunkPrefix {T : Type} (items : Slice T) (i : Usize) : alloc.vec.Vec T :=
  .mk (.from (items.val.take i.val) (by
    have := List.length_take_le i.val items.val
    scalar_tac))

theorem chunkPrefix.val_take {T : Type} (items : Slice T) (i : Usize) :
    (chunkPrefix items i).val = items.val.take i.val := by
  simp [chunkPrefix, alloc.vec.Vec.val]

def chunkState {T : Type} (items : Slice T) (i : Usize) (n : U8) : Option (alloc.vec.Vec T) :=
  if n = 0#u8 then none else some (chunkPrefix items i)

theorem alloc.vec.Vec.deref_slice {T : Type} (v : alloc.vec.Vec T) : v.deref = v.slice := by
  apply Slice.ext
  simp [alloc.vec.Vec.deref, alloc.vec.Vec.val]

/-- Successful indexing gives an in-order segment of the source, with endpoints
    within the slice. The endpoints need not be proved from the sizing policy. -/
theorem Slice.segment_ok {T : Type} {items segment : Slice T} {start stop : Usize}
    (h : core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩ = ok segment) :
    start.val ≤ stop.val ∧ stop.val ≤ items.length ∧ segment.val = items.val.slice start.val stop.val := by
  unfold core.slice.index.Slice.index core.slice.index.SliceIndexRangeUsizeSlice
    core.slice.index.SliceIndexRangeUsizeSlice.index at h
  simp only at h
  split at h
  · rename_i hb
    rw [Result.ok.injEq] at h
    subst segment
    exact ⟨by scalar_tac, by scalar_tac, by simp⟩
  · simp at h

theorem chunkPrefix.val_append {T : Type} {items segment : Slice T} {start stop : Usize}
    (h : core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩ = ok segment) :
    (chunkPrefix items start).val ++ segment.val = (chunkPrefix items stop).val := by
  obtain ⟨hle, _, hs⟩ := Slice.segment_ok h
  simp only [chunkPrefix.val_take, hs, List.slice]
  rw [← List.take_add, Nat.add_sub_of_le hle]

/-- A repeated field's writer and decoder agree on each segment. The successful
    chunk loop composes these sections into one installation of the whole array. -/
theorem writeChunks.wrote {T M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    (get : M → Option (alloc.vec.Vec T)) (set : M → Option (alloc.vec.Vec T) → M)
    (hget : ∀ m v, get (set m v) = v) (hset : ∀ m v w, set (set m v) w = set m w)
    (items : Slice T) (out : alloc.vec.Vec U8)
    (body : (alloc.vec.Vec U8 × Usize × U8) → Result
      (ControlFlow (alloc.vec.Vec U8 × Usize × U8) (core.result.Result U8 codec.TooLarge × alloc.vec.Vec U8)))
    (hbody : ∀ o start n, start.val ≤ items.length → (n = 0#u8 → start = 0#usize) →
      Returns (body (o, start, n)) (fun r =>
      match r with
      | .cont (o', stop, n') =>
        stop.val ≤ items.length ∧ n'.val = n.val + 1 ∧
        SecWrote lp (fun m => get m = chunkState items start n)
          (fun m => set m (some (chunkPrefix items stop))) o o' 1#u8
      | .done (r, o') => ∀ k, r = .Ok k → start = Slice.len items ∧ n ≠ 0#u8 ∧ k = n ∧ o' = o)) :
    Returns (loop body (out, 0#usize, 0#u8)) (fun p => ∀ k, p.1 = .Ok k →
      SecWrote lp (fun m => get m = none) (fun m => set m (some (.mk items))) out p.2 k) := by
  let G := fun start (n : U8) (m : M) =>
    if n = 0#u8 then m else set m (some (chunkPrefix items start))
  apply Returns.loop (fun (p : alloc.vec.Vec U8 × Usize × U8) => U8.max - p.2.2.val)
    (fun (o, start, n) => start.val ≤ items.length ∧ (n = 0#u8 → start = 0#usize) ∧
      SecWrote lp (fun m => get m = none) (G start n) out o n)
  · rintro ⟨o, start, n⟩ ⟨hstart, hzero, hinv⟩ r hr
    have hb := hbody o start n hstart hzero r hr
    cases r with
    | cont x =>
      obtain ⟨o', stop, n'⟩ := x
      obtain ⟨hstop, hn, bs', ho', hstep⟩ := hb
      obtain ⟨bs, ho, hrun⟩ := hinv
      have hne : n' ≠ 0#u8 := by scalar_tac
      have he : ∀ m, get m = none → get (G start n m) = chunkState items start n := by
        intro m hm
        by_cases z : n = 0#u8 <;> simp [G, chunkState, z, hm, hget]
      have hcomp : ∀ m : M, get m = none →
          (fun m => set m (some (chunkPrefix items stop))) (G start n m) = G stop n' m := by
        intro m _
        by_cases z : n = 0#u8 <;> simp [G, z, hne, hset]
      refine ⟨⟨hstop, fun hz => (hne hz).elim, bs ++ bs', by simp [ho, ho'], ?_⟩, by scalar_tac⟩
      rw [hn]
      exact (hrun.append (fun _ h => h) he hstep).congr hcomp
    | done y =>
      intro k hk
      obtain ⟨he, hn, rfl, ho'⟩ := hb k hk
      obtain ⟨bs, ho, hrun⟩ := hinv
      have hfull : chunkPrefix items (Slice.len items) = alloc.vec.Vec.mk items := by
        apply alloc.vec.Vec.ext
        change (chunkPrefix items (Slice.len items)).val = items.val
        rw [chunkPrefix.val_take, Slice.len_val, List.take_length]
      exact ⟨bs, ho' ▸ ho, hrun.congr (fun _ _ => by simp [G, he, hn, hfull])⟩
  · refine ⟨by simp, fun _ => rfl, [], by simp, ?_⟩
    rw [show G 0#usize 0#u8 = id by funext m; simp [G]]
    exact LoopRuns.nil lp _

/-- Interpret a counted segment either as the first section or as an append.
    The given result is a prefix of the original slice, so the decoder's
    capacity check is satisfied by construction. -/
theorem chunkPrefix.reads {T : Type}
    {rc : codec.Cursor → Result (core.result.Result U16 codec.ErrorKind × codec.Cursor)}
    {dec : codec.Cursor → Result (core.result.Result T codec.ErrorKind × codec.Cursor)} {K : Usize}
    {rd : codec.Cursor → Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    {into : codec.Cursor → alloc.vec.Vec T →
      Result (core.result.Result Unit codec.ErrorKind × codec.Cursor × alloc.vec.Vec T)}
    (hrd : rd = readArray rc (readArrayLoop dec) K) (hinto : into = readArrayInto rc dec K)
    {items segment : Slice T} {start stop : Usize} {n : U8} {bs : List U8}
    (hzero : n = 0#u8 → start = 0#usize)
    (hs : core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩ = ok segment)
    (hread : Reads rd (.mk segment) bs) :
    (n = 0#u8 → Reads rd (chunkPrefix items stop) bs) ∧
    (∀ c tail, c.Starts (bs ++ tail) →
      ∃ c', into c (chunkPrefix items start) = ok (.Ok (), c', chunkPrefix items stop) ∧
        c'.bytes = c.bytes ∧ c'.Starts tail) := by
  have happ := chunkPrefix.val_append hs
  constructor
  · intro hz
    have he : alloc.vec.Vec.mk segment = chunkPrefix items stop := by
      apply alloc.vec.Vec.ext
      change segment.val = (chunkPrefix items stop).val
      rw [hzero hz, chunkPrefix.val_take, show (0#usize).val = 0 from rfl, List.take_zero, List.nil_append] at happ
      exact happ
    simpa only [he] using hread
  · intro c tail hc
    obtain ⟨c', h, hb, ht⟩ := hread c tail hc
    rw [hrd] at h
    have hfit : (chunkPrefix items start).length + (alloc.vec.Vec.mk segment).length ≤ Usize.max := by
      rw [alloc.vec.Vec.length, alloc.vec.Vec.length, ← List.length_append]
      change ((chunkPrefix items start).val ++ segment.val).length ≤ Usize.max
      rw [happ]
      exact Slice.length_ineq (chunkPrefix items stop).slice
    obtain ⟨v, e, hv⟩ := readArrayInto.appends h hfit
    have he : v = chunkPrefix items stop := by
      apply alloc.vec.Vec.ext
      rw [hv]
      exact happ
    exact ⟨c', by simpa only [hinto, he] using e, hb, ht⟩

def writeSegment16 {T : Type}
    (wr : alloc.vec.Vec U8 → Slice T → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8))
    (items : Slice T) (out : alloc.vec.Vec U8) (id : U8) (start stop : Usize) :=
  writeSection16Returning id (fun o => do
    let segment ← core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩
    wr o segment) out stop

theorem writeSegment16.wroteChunk {T : Type}
    {wr : alloc.vec.Vec U8 → Slice T → Result (core.result.Result Unit codec.TooLarge × alloc.vec.Vec U8)}
    {rd : codec.Cursor → Result (core.result.Result (alloc.vec.Vec T) codec.ErrorKind × codec.Cursor)}
    (items : Slice T) (out : alloc.vec.Vec U8) (id : U8) (start stop : Usize)
    (hwr : ∀ o segment, (∀ e ∈ segment.val, e ∈ items.val) →
      Returns (wr o segment) (fun p => p.1 = .Ok () → Wrote o p.2 (Reads rd (.mk segment)))) :
    Returns (writeSegment16 wr items out id start stop) (fun p => ∀ end', p.1 = .Ok end' →
      Wrote out p.2 (Section16 id (fun bs => ∃ segment,
        core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, end'⟩ = ok segment ∧
        Reads rd (.mk segment) bs))) := by
  have hbody : ∀ o, Returns (do
      let segment ← core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩
      wr o segment) (fun p => p.1 = .Ok () → Wrote o p.2 (fun bs => ∃ segment,
        core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice T) items ⟨start, stop⟩ = ok segment ∧
        Reads rd (.mk segment) bs)) := by
    intro o y h hy
    obtain ⟨segment, hs, h⟩ := bind_ok_inv h
    have hmem : ∀ e ∈ segment.val, e ∈ items.val := by
      intro e he
      rw [(Slice.segment_ok hs).2.2] at he
      exact List.mem_of_mem_drop (List.mem_of_mem_take (by simpa [List.slice] using he))
    obtain ⟨bs, e, hread⟩ := hwr o segment hmem y h hy
    exact ⟨bs, e, segment, hs, hread⟩
  intro p h end' he
  obtain ⟨rfl, hw⟩ := writeSection16Returning.wrote hbody out stop p h end' he
  exact hw

/-- The body shared by the generated chunk loops, including the special first
    round for an empty, present array. -/
def writeChunksBody {T : Type}
    (write : Slice T → alloc.vec.Vec U8 → U8 → Usize → Bool →
      Result (core.result.Result Usize codec.TooLarge × alloc.vec.Vec U8))
    (items : Slice T) (id available : U8) (o : alloc.vec.Vec U8) (start : Usize) (n : U8) :
    Result (ControlFlow (alloc.vec.Vec U8 × Usize × U8) (core.result.Result U8 codec.TooLarge × alloc.vec.Vec U8)) :=
  let next := do
    let (r, o') ← write items o id start (n < available)
    match r with
    | .Ok stop =>
      let n' ← n + 1#u8
      ok (.cont (o', stop, n'))
    | .Err e => ok (.done (.Err e, o'))
  if start < Slice.len items then next
  else if n = 0#u8 then next
  else ok (.done (.Ok n, o))

theorem writeChunksBody.wrote {T M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    (get : M → Option (alloc.vec.Vec T)) (set : M → Option (alloc.vec.Vec T) → M)
    (write : Slice T → alloc.vec.Vec U8 → U8 → Usize → Bool →
      Result (core.result.Result Usize codec.TooLarge × alloc.vec.Vec U8))
    (items : Slice T) (id available : U8) (o : alloc.vec.Vec U8) (start : Usize) (n : U8)
    (hstart : start.val ≤ items.length)
    (hchunk : Returns (write items o id start (n < available)) (fun p => ∀ stop, p.1 = .Ok stop →
      stop.val ≤ items.length ∧ SecWrote lp (fun m => get m = chunkState items start n)
        (fun m => set m (some (chunkPrefix items stop))) o p.2 1#u8)) :
    Returns (writeChunksBody write items id available o start n) (fun r =>
      match r with
      | .cont (o', stop, n') =>
        stop.val ≤ items.length ∧ n'.val = n.val + 1 ∧
        SecWrote lp (fun m => get m = chunkState items start n)
          (fun m => set m (some (chunkPrefix items stop))) o o' 1#u8
      | .done (r, o') => ∀ k, r = .Ok k → start = Slice.len items ∧ n ≠ 0#u8 ∧ k = n ∧ o' = o) := by
  intro p h
  unfold writeChunksBody at h
  dsimp only at h
  by_cases hstep : start < Slice.len items ∨ n = 0#u8
  · have he : ∀ {α : Type} (a b : α),
        (if start < Slice.len items then a else if n = 0#u8 then a else b) = a := by
      intro α a b
      rcases hstep with hlt | hzero
      · rw [ite_eq_left hlt]
      · simp only [hzero, ↓reduceIte, ite_self]
    rw [he] at h
    obtain ⟨⟨r, o'⟩, hw, h⟩ := bind_ok_inv h
    cases r with
    | Err e =>
      simp only [uncurry_apply_pair, Result.ok.injEq] at h
      subst p
      intro k hk
      cases hk
    | Ok stop =>
      simp only [uncurry_apply_pair] at h
      obtain ⟨n', ha, h⟩ := bind_ok_inv h
      rw [Result.ok.injEq] at h
      subst p
      obtain ⟨hlen, hstep⟩ := hchunk _ hw stop rfl
      have hsum := UScalar.add_equiv n 1#u8
      rw [ha] at hsum
      exact ⟨hlen, by simpa using hsum.2.1, hstep⟩
  · have hlt : ¬ start < Slice.len items := fun h => hstep (.inl h)
    have hn : n ≠ 0#u8 := fun h => hstep (.inr h)
    simp only [hlt, hn, ↓reduceIte, Result.ok.injEq] at h
    subst p
    intro k hk
    cases hk
    exact ⟨by scalar_tac, hn, rfl, rfl⟩

theorem SecAcc.start {M : Type}
    (lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor))
    (d : M) {out o : alloc.vec.Vec U8} (h : alloc.vec.Vec.push out 0#u8 = ok o) : SecAcc lp d id out o 0#u8 :=
  ⟨[], by simp [alloc.vec.Vec.push_ok h], LoopRuns.nil lp _⟩

theorem SecAcc.step {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {d : M} {G g : M → M} {P : M → Prop} {out o o' : alloc.vec.Vec U8} {count n count' : U8}
    (hacc : SecAcc lp d G out o count) (hw : SecWrote lp P g o o' n) (hp : P (G d))
    (hadd : count + n = ok count') : SecAcc lp d (g ∘ G) out o' count' := by
  obtain ⟨bs, e, hr⟩ := hacc
  obtain ⟨bs', e', hr'⟩ := hw
  have hc : count'.val = count.val + n.val := by
    have h := UScalar.add_equiv count n
    rw [hadd] at h
    simpa using h.2.1
  exact ⟨bs ++ bs', by simp [e', e], hc ▸ hr.append (fun _ hm => hm) (fun _ hm => hm ▸ hp) hr'⟩

/-- Once the count is stored over its placeholder, the bytes are the count and the sections. -/
theorem SecAcc.finish {M : Type}
    {lp : codec.Cursor → U8 → M → U8 → Result (core.result.Result M codec.ErrorKind × codec.Cursor)}
    {d : M} {G : M → M} {out o : alloc.vec.Vec U8} {count x : U8} {back : U8 → alloc.vec.Vec U8}
    (hacc : SecAcc lp d G out o count)
    (hidx : alloc.vec.Vec.index_mut (core.slice.index.SliceIndexUsizeSlice U8) o (alloc.vec.Vec.len out) = ok (x, back)) :
    ∃ bs, (back count).val = out.val ++ count :: bs ∧ LoopRuns lp (fun m => m = d) G bs count.val := by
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
    | have $W := fun n hn => $lem _ _ _ _ $hs n hn
    | have $W := fun n hn => $lem _ _ (by assumption) _ $hs n hn
    | have $W := fun n hn => $lem _ _ _ (by assumption) _ $hs n hn))

open Lean Meta Elab Tactic in
private meta def sectionAction (h : Ident) : TacticM Name := withMainContext do
  let ty ← instantiateMVars (← getLocalDeclFromUserName h.getId).type
  let lhs := ty.appFn!.appArg!
  let .app (.app _ action) _ := lhs
    | throwError "expected a bound section encoder operation, got {lhs}"
  let .const f _ := action.getAppFn
    | throwError "expected a named section encoder operation, got {action}"
  return f

open Lean Elab Tactic in
syntax "sec_steps " ident ident ident ident ident : tactic

open Lean Elab Tactic in
elab "sec_count " A:ident h:ident hs:ident n:ident hdec:ident hend:ident value:ident : tactic => do
  let action ← sectionAction h
  let add ← `(tactic| (
    obtain ⟨cnt, hc, $h⟩ := bind_ok_inv $h
    sec_have $hs W
    have $A := SecAcc.step $A (W $n rfl) rfl hc
    clear W $hs hc
    sec_steps $A $h $hdec $hend $value))
  if action == ``HSub.hSub then
    evalTactic (← `(tactic| (
      obtain ⟨space, -, $h⟩ := bind_ok_inv $h
      try dsimp only at $h:ident
      split at $h:ident
      · $add:tactic
      · simp only [Result.ok.injEq] at $h:ident
        subst $h
        intro hh
        cases hh)))
  else if action == ``HAdd.hAdd then
    evalTactic add
  else throwError "expected checked or unchecked section count, got {action}"

open Lean Elab Tactic in
/-- Consume section calls and budget calculations, then store the count and
    replay the accumulated sections through the decoder. -/
elab_rules : tactic
  | `(tactic| sec_steps $A $h $hdec $hend $value) => do
    let action ← sectionAction h
    if action == ``HSub.hSub then
      evalTactic (← `(tactic| (
        obtain ⟨space, -, $h⟩ := bind_ok_inv $h
        sec_steps $A $h $hdec $hend $value)))
    else if action == ``Aeneas.Std.alloc.vec.Vec.index_mut then
      evalTactic (← `(tactic| (
        obtain ⟨⟨x, back⟩, hi, $h⟩ := bind_ok_inv $h
        simp only [uncurry_apply_pair, Result.ok.injEq] at $h:ident
        subst $h
        intro _
        obtain ⟨bs, e, hr⟩ := SecAcc.finish $A hi
        refine ⟨_ :: bs, e, ?_⟩
        have R := sectioned_reads $hdec $hend hr
        convert R using 1
        cases $value:ident
        simp)))
    else if (`minga_wire.generated.encode).isPrefixOf action && action.getString!.endsWith "_section" then
      evalTactic (← `(tactic| (
        obtain ⟨⟨r, o⟩, hs, $h⟩ := bind_ok_inv $h
        cases r with
        | Err e =>
          simp only [uncurry_apply_pair, Result.ok.injEq] at $h:ident
          subst $h
          intro hh
          cases hh
        | Ok n =>
          simp only [uncurry_apply_pair] at $h:ident
          sec_count $A $h hs n $hdec $hend $value)))
    else throwError "unexpected section encoder operation {action}"

open Lean Meta Elab Command in
private meta def proveRepeatableSection (esec DB SEC L stepThm structName field chunks : Name)
    (idLit : TSyntax `term) : CommandElabM (Option (Name × Name)) := do
  let env ← getEnv
  let encNs := `minga_wire.generated.encode
  let decNs := `minga_wire.generated.decode
  let id (n : Name) := mkIdent (`_root_ ++ n)
  let used (fn : Name) (ns : Name) (stem : String) : CommandElabM Name := do
    let some n := ((env.find? fn).bind (·.value?)).bind fun v =>
        v.getUsedConstants.find? fun n => ns.isPrefixOf n && n.getString!.startsWith stem
      | throwError "{fn}: no {stem} helper"
    pure n
  let rd ← used DB decNs "read_array_"
  let into := rd.appendAfter "_into"
  let rdLoop := rd.appendAfter "_loop"
  let rdBody := rdLoop ++ `body
  let intoLoop := into.appendAfter "_loop"
  let intoBody := intoLoop ++ `body
  let elemDec ← used rdBody decNs "decode_"
  let some div := ((env.find? rd).bind (·.value?)).bind fun v =>
      v.find? (·.isAppOfArity ``HDiv.hDiv 6)
    | throwError "{rd}: no minimum element width"
  let minWidth ← liftTermElabM (PrettyPrinter.delab div.appArg!)
  let chunk := Name.mkSimple ((chunks.getString!.dropEnd 1).toString) |> (encNs ++ ·)
  let wr ← used chunk encNs "write_array_"
  let chunkLoop := chunks.appendAfter "_loop"
  let chunkBody := chunkLoop ++ `body
  let f := mkIdent field
  let readsThm := esec ++ `chunk_reads
  let encodeThm := esec ++ `chunk_wrote
  let wroteThm := esec ++ `sec_wrote
  let intoResult ← `(command|
    theorem $(id readsThm) (items : Slice _) (start stop : Usize) (n : U8)
        (hzero : n = 0#u8 → start = 0#usize) (S : List U8)
        (hS : Section16 $idLit (fun bs => ∃ segment,
          core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice _) items ⟨start, stop⟩ = ok segment ∧
          Reads $(id DB) (.mk segment) bs) S) :
        SecReads $(id SEC) (fun m => m.$f = chunkState items start n)
          (fun m => { m with $f:ident := some (chunkPrefix items stop) }) S ∧ stop.val ≤ items.length := by
      obtain ⟨len, hi, lo, bs, hhi, hlo, hlen, hS, segment, hi', hr⟩ := hS
      subst S
      refine ⟨?_, (Slice.segment_ok hi').2.1⟩
      intro c tail m hm hc
      obtain ⟨w, c', e, hb, hs, hw⟩ :=
        framing.next_section.reads16 $idLit len hi lo hhi hlo bs tail hlen c (by simpa using hc)
      have freshLoop : $(id rdLoop) = readArrayLoop $(id elemDec) := by
        funext c count items index
        unfold $(id rdLoop) readArrayLoop
        congr 1
        funext ⟨a, b, i⟩
        show $(id rdBody) count a b i = readArrayBody _ count a b i
        unfold $(id rdBody) readArrayBody
        split
        · congr 1
          funext ⟨r, c1⟩
          cases r <;> rfl
        · rfl
      have appendLoop : $(id intoLoop) = readArrayIntoLoop $(id elemDec) := by
        funext c items count index
        unfold $(id intoLoop) readArrayIntoLoop
        congr 1
        funext ⟨a, b, i⟩
        show $(id intoBody) count a b i = readArrayIntoBody _ count a b i
        unfold $(id intoBody) readArrayIntoBody
        split
        · congr 1
          funext ⟨r, c1⟩
          cases r <;> rfl
        · rfl
      have H := chunkPrefix.reads (rc := codec.Cursor.read_u16) (dec := $(id elemDec))
        (K := $minWidth) (into := $(id into))
        (by
          funext c
          unfold $(id DB) $(id rd) readArray
          rw [freshLoop]
          congr 1
          funext ⟨r, c1⟩
          cases r <;> rfl)
        (by
          funext c items
          unfold $(id into) readArrayInto
          rw [appendLoop]
          congr 1
          funext ⟨r, c1⟩
          cases r <;> rfl)
        hzero hi' hr
      refine ⟨c', ?_, hb, hs⟩
      by_cases hz : n = 0#u8
      · obtain ⟨w', ew, hbw, hsw⟩ := H.1 hz w [] (by simpa using hw)
        have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
        unfold $(id SEC)
        simp [e, hm, chunkState, hz, ew, hend] <;> rfl
      · obtain ⟨w', ew, hbw, hsw⟩ := H.2 w [] (by simpa using hw)
        have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
        unfold $(id SEC)
        simp [e, hm, chunkState, hz, ew, hend] <;> rfl)
  elabCommand intoResult
  -- Once the index operation succeeds, its exact endpoints matter; the size
  -- calculation that selected them does not have to be evaluated by the proof.
  let finish ← `(tactic| (
    obtain ⟨out1, h1, h⟩ := bind_ok_inv h
    try dsimp only at h
    obtain ⟨s, hs, h⟩ := bind_ok_inv h
    obtain ⟨out2, h2, h⟩ := bind_ok_inv h
    obtain ⟨segment, hseg, h⟩ := bind_ok_inv h
    exact writeSegment16.wroteChunk items out $idLit start stop hwr p
      (by
        simp only [writeSegment16, writeSection16Returning, h1, hs, h2, hseg, bind_ok, bind_tc_ok]
        exact h) last hn))
  let reject ← `(tactic| (simp only [Result.ok.injEq] at h; subst p; cases hn))
  let measure? := ((env.find? chunk).bind (·.value?)).any fun v =>
    v.getUsedConstants.any fun f => f.getString!.startsWith "measure_array_"
  let endpoint ← if measure? then `(tactic| (
    obtain ⟨stop, -, h⟩ := bind_ok_inv h
    split at h
    · dsimp only at h
      split at h
      · $reject:tactic
      · $finish:tactic
    · $finish:tactic))
  else `(tactic| (
    obtain ⟨left, -, h⟩ := bind_ok_inv h
    obtain ⟨stop, -, h⟩ := bind_ok_inv h
    $finish:tactic))
  elabCommand (← `(command|
    set_option Elab.async false in
    theorem $(id encodeThm) (items : Slice _) (out : alloc.vec.Vec U8) (start : Usize) (slot : Bool)
        (hwr : ∀ o segment, (∀ e ∈ segment.val, e ∈ items.val) →
          Returns ($(id wr) o segment) (fun p => p.1 = .Ok () → Wrote o p.2 (Reads $(id DB) (.mk segment)))) :
        Returns ($(id chunk) items out $idLit start slot) (fun p => ∀ last, p.1 = .Ok last →
          Wrote out p.2 (Section16 $idLit (fun bs => ∃ segment,
            core.slice.index.Slice.index (core.slice.index.SliceIndexRangeUsizeSlice _) items ⟨start, last⟩ = ok segment ∧
            Reads $(id DB) (.mk segment) bs))) := by
      intro p h last hn
      unfold $(id chunk) at h
      split at h
      · $endpoint:tactic
      · $reject:tactic))
  let elems := env.contains (wr ++ `wrote_elems)
  let writer ← if elems then
    `(tactic| simpa only [alloc.vec.Vec.deref_slice] using
      $(id (wr ++ `wrote_elems)) o (.mk segment) (fun e he => hprod _ rfl e (hmem e he)))
  else `(tactic| simpa only [alloc.vec.Vec.deref_slice] using $(id (wr ++ `wrote)) o (.mk segment))
  let binders ← if elems then
    pure #[← `(bracketedBinder| (hprod : ∀ v, value = some v → ∀ e ∈ v.val, Produced $(id elemDec) e))]
  else pure #[]
  elabCommand (← `(command|
    set_option Elab.async false in
    theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8) (available : U8) $binders* :
        Returns ($(id esec) value out available) (fun p => ∀ n, p.1 = .Ok n →
          SecWrote $(id L) (fun m => m.$f = none) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
      cases value with
      | none =>
        intro y h n hn
        simp only [$(id esec):ident, Result.ok.injEq] at h
        subst y
        cases hn
        exact ⟨[], by simp, LoopRuns.nil _ _⟩
      | some v =>
        unfold $(id esec) $(id chunks) $(id chunkLoop)
        apply writeChunks.wrote (lp := $(id L)) (fun m : $(id structName) => m.$f)
          (fun m x => { m with $f:ident := x }) (fun _ _ => rfl) (fun _ _ _ => rfl)
        intro o start n hstart hzero
        change Returns ($(id chunkBody) (alloc.vec.Vec.deref v) $idLit available o start n) _
        rw [show $(id chunkBody) (alloc.vec.Vec.deref v) $idLit available o start n =
          writeChunksBody $(id chunk) v.slice $idLit available o start n by
            rw [alloc.vec.Vec.deref_slice]
            rfl]
        apply writeChunksBody.wrote (lp := $(id L)) (fun m : $(id structName) => m.$f)
          (fun m x => { m with $f:ident := x }) $(id chunk) v.slice $idLit available o start n hstart
        intro p h stop hstop
        have hwr : ∀ o segment, (∀ e ∈ segment.val, e ∈ v.val) →
            Returns ($(id wr) o segment) (fun p => p.1 = .Ok () →
              Wrote o p.2 (Reads $(id DB) (.mk segment))) := by
          intro o segment hmem
          refine Returns.mono (?_ : Returns _ (fun p => p.1 = .Ok () → Wrote o p.2 (Reads $(id rd) (.mk segment)))) ?_
          · $writer:tactic
          · intro p hp h
            obtain ⟨bs, e, hr⟩ := hp h
            exact ⟨bs, e, Reads.of_eq (by intro c; rfl) hr⟩
        obtain ⟨S, e, hr⟩ := $(id encodeThm) _ o start _ hwr p h stop hstop
        obtain ⟨hread, hlen⟩ := $(id readsThm) _ start stop n hzero S hr
        exact ⟨hlen, S, e, LoopRuns.of_sec $(id stepThm) hread⟩))
  pure (if elems then some (rd, elemDec) else none)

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
      theorem $(id decThm) (c c1 : codec.Cursor) (count : U8) (h : c.read_u8 = ok (.Ok count, c1)) :
          $(id D) c = $(id L) c1 count ($dTerm : $(id structName)) 0#u8 := by
        unfold $(id D)
        simp [h, $(id dflt):ident, $optDflt:ident]))
    let secs := (topVal.getUsedConstants.filter fun c =>
      encNs.isPrefixOf c && c.getString!.endsWith "_section").qsort (fun a b => a.toString < b.toString)
    let mut cond : Array (Name × Name × Option (Name × Name)) := #[]
    for esec in secs do
      let field := ((esec.getString!.drop ("encode_".length + msg.length + 1)).dropEnd "_section".length).toString
      let B := encNs ++ Name.mkSimple ("encode_" ++ msg ++ "_" ++ field)
      let DB := decNs ++ Name.mkSimple ("decode_" ++ msg ++ "_" ++ field)
      let some secVal := (env.find? esec).bind (·.value?) | throwError "{esec}: no body"
      if let some chunks := secVal.getUsedConstants.find? fun n =>
          encNs.isPrefixOf n && n.getString!.endsWith "_chunks" then
        let some app := secVal.find? fun e => e.isAppOfArity chunks 4
          | throwError "{esec}: no chunk encoder call"
        let idLit ← liftTermElabM (PrettyPrinter.delab app.appFn!.appArg!)
        if let some arrInfo ← proveRepeatableSection esec DB SEC L stepThm structName (Name.mkSimple field) chunks idLit then
          cond := cond.push (Name.mkSimple field, DB, some arrInfo)
        continue
      let some pushApp := secVal.find? fun e => e.isAppOfArity ``Aeneas.Std.alloc.vec.Vec.push 3
        | throwError "{esec}: no section id"
      let idLit ← liftTermElabM (PrettyPrinter.delab pushApp.appArg!)
      let wide := secVal.getUsedConstants.contains `minga_wire.codec.patch_len32
      let f := mkIdent (Name.mkSimple field)
      let readsThm := esec ++ `sec_reads
      let wroteThm := esec ++ `sec_wrote
      if wide then
        elabCommand (← `(command|
          theorem $(id readsThm) (v : _) (S : List U8) (hS : Section32 $idLit (Reads $(id DB) v) S) :
              SecReads $(id SEC) (fun m => m.$f = none) (fun m => { m with $f:ident := some v }) S := by
            intro c tail m hm hc
            obtain ⟨n, x0, x1, x2, x3, bs, h0, h1, h2, h3, hn, hSe, hP⟩ := hS
            subst hSe
            obtain ⟨w, c', e, hb, hs, hw⟩ :=
              framing.next_section.reads32 $idLit n x0 x1 x2 x3 h0 h1 h2 h3 bs tail hn c (by simpa using hc)
            obtain ⟨w', ew, hbw, hsw⟩ := hP w [] (by simpa using hw)
            refine ⟨c', ?_, hb, hs⟩
            unfold $(id SEC)
            have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
            simp [e, hm, ew, hend]
            rfl))
      else
        elabCommand (← `(command|
          theorem $(id readsThm) (v : _) (S : List U8) (hS : Section16 $idLit (Reads $(id DB) v) S) :
              SecReads $(id SEC) (fun m => m.$f = none) (fun m => { m with $f:ident := some v }) S := by
            intro c tail m hm hc
            obtain ⟨n, hi, lo, bs, hhi, hlo, hn, hSe, hP⟩ := hS
            subst hSe
            obtain ⟨w, c', e, hb, hs, hw⟩ :=
              framing.next_section.reads16 $idLit n hi lo hhi hlo bs tail hn c (by simpa using hc)
            obtain ⟨w', ew, hbw, hsw⟩ := hP w [] (by simpa using hw)
            refine ⟨c', ?_, hb, hs⟩
            unfold $(id SEC)
            have hend : w'.pos.val = w.bytes.val.length := by rw [hsw.at_end, hbw]
            simp [e, hm, ew, hend]
            rfl))
      let ws := mkIdent (if wide then ``minga_wire.writeSection32.wrote else ``minga_wire.writeSection16.wrote)
      let secPred := mkIdent (if wide then ``minga_wire.Section32 else ``minga_wire.Section16)
      let someCaseTac (encStep : TSyntax `tactic) := `(tactic| (
        refine Returns.mono (?_ : Returns _ (fun p => ∀ n, p.1 = .Ok n → n = 1#u8 ∧
          Wrote out p.2 ($secPred $idLit (Reads $(id DB) v)))) ?_
        · $encStep:tactic
        · rintro p hp n hn
          obtain ⟨hn1, S, e, hS⟩ := hp n hn
          subst hn1
          exact ⟨S, e, LoopRuns.of_sec $(id stepThm) ($(id readsThm) v S hS)⟩))
      let someCase ← someCaseTac (← `(tactic| first
        | exact $ws:ident (id := $idLit) (enc := $(id B) (alloc.vec.Vec.deref v)) (P := Reads $(id DB) v)
            (fun o => by wrote_lemma) out
        | exact $ws:ident (id := $idLit) (enc := $(id B) v) (P := Reads $(id DB) v) (fun o => by wrote_lemma) out))
      let noneCase ← `(tactic| (
        intro y h
        unfold $(id esec) at h
        simp only [Result.ok.injEq] at h
        subst h
        intro n hn
        simp only [core.result.Result.Ok.injEq] at hn
        subst hn
        exact ⟨[], by simp, LoopRuns.nil _ _⟩))
      let saved ← get
      elabCommand (← `(command|
        set_option Elab.async false in
        theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8) :
            Returns ($(id esec) value out) (fun p => ∀ n, p.1 = .Ok n →
              SecWrote $(id L) (fun m => m.$f = none) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
          cases value with
          | none => $noneCase:tactic
          | some v => $someCase:tactic))
      if ((← get).messages.toList.filter (·.severity == .error)).length > (saved.messages.toList.filter (·.severity == .error)).length then
        let firstTry := (← get).messages
        set saved
        let rd? := ((env.find? DB).bind (·.value?)).bind fun v =>
          v.getUsedConstants.find? fun u => decNs.isPrefixOf u && u.getString!.startsWith "read_array_"
        let wr? := ((env.find? B).bind (·.value?)).bind fun v =>
          v.getUsedConstants.find? fun u => encNs.isPrefixOf u && u.getString!.startsWith "write_array_"
        let arrInfo? : Option (Name × Name × Name) := do
          let rd ← rd?
          let wr ← wr?
          let rdBody := rd.appendAfter "_loop" ++ `body
          let rdBodyVal ← (env.find? rdBody).bind (·.value?)
          let elemDec ← rdBodyVal.getUsedConstants.find? fun u =>
            decNs.isPrefixOf u && u.getString!.startsWith "decode_" && !u.getString!.startsWith "decode_array"
          guard (env.contains (wr ++ `wrote_elems))
          return (rd, wr, elemDec)
        if let some (rd, wr, elemDec) := arrInfo? then
          cond := cond.push (Name.mkSimple field, DB, some (rd, elemDec))
          let someElems ← someCaseTac (← `(tactic|
            exact $ws:ident (id := $idLit) (enc := $(id B) (alloc.vec.Vec.deref v)) (P := Reads $(id DB) v)
              (fun o => by
                unfold $(id B)
                refine Returns.mono ($(id (wr ++ `wrote_elems)) o v (hprod v rfl)) ?_
                intro p hp h
                obtain ⟨bs, e, R⟩ := hp h
                exact ⟨bs, e, Reads.of_eq (by intro c; unfold $(id DB); rfl) R⟩) out))
          elabCommand (← `(command|
            set_option Elab.async false in
            theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8)
                (hprod : ∀ v, value = some v → ∀ e ∈ v.val, Produced $(id elemDec) e) :
                Returns ($(id esec) value out) (fun p => ∀ n, p.1 = .Ok n →
                  SecWrote $(id L) (fun m => m.$f = none) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
              cases value with
              | none => $noneCase:tactic
              | some v => $someElems:tactic))
        else
          cond := cond.push (Name.mkSimple field, DB, none)
          elabCommand (← `(command|
            set_option Elab.async false in
            theorem $(id wroteThm) (value : Option _) (out : alloc.vec.Vec U8)
                (hprod : ∀ v, value = some v → Produced $(id DB) v) :
                Returns ($(id esec) value out) (fun p => ∀ n, p.1 = .Ok n →
                  SecWrote $(id L) (fun m => m.$f = none) (fun m => { m with $f:ident := value.or m.$f }) out p.2 n) := by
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
        have A := SecAcc.start $(id L) ($dTerm : $(id structName)) h0
        sec_steps A h $(id decThm) $(id endThm) value))
    if ((← get).messages.toList.filter (·.severity == .error)).length > (saved.messages.toList.filter (·.severity == .error)).length then
      set saved
      let secFnVal := (env.find? SEC).bind (·.value?)
      let intoFns := match secFnVal with
        | some v => (v.getUsedConstants.filter fun u =>
            decNs.isPrefixOf u && u.getString!.endsWith "_into").qsort (fun a b => a.toString < b.toString)
        | none => #[]
      for intoFn in intoFns do
        if (← getEnv).contains (intoFn ++ `produced) then continue
        let intoLoop := intoFn.appendAfter "_loop"
        let intoBody := intoLoop ++ `body
        let some intoBodyVal := (env.find? intoBody).bind (·.value?) | continue
        let some elemDec := intoBodyVal.getUsedConstants.find? fun u =>
          decNs.isPrefixOf u && u.getString!.startsWith "decode_" && !u.getString!.startsWith "decode_array"
          | continue
        elabCommand (← `(command|
          set_option Elab.async false in
          theorem $(id (intoFn ++ `produced)) {c c' : codec.Cursor} {items items' : alloc.vec.Vec _} {r : _}
              (hinv : ∀ e ∈ items.val, Produced $(id elemDec) e)
              (h : $(id intoFn) c items = ok (r, c', items')) :
              ∀ e ∈ items'.val, Produced $(id elemDec) e := by
            have hlp : $(id intoLoop) = readArrayIntoLoop $(id elemDec) := by
              funext c items count index
              unfold $(id intoLoop) readArrayIntoLoop
              congr 1
              funext ⟨a, b, i⟩
              show $(id intoBody) count a b i = readArrayIntoBody _ count a b i
              unfold $(id intoBody) readArrayIntoBody
              split
              · congr 1
                funext ⟨r, c1⟩
                cases r <;> rfl
              · rfl
            unfold $(id intoFn) at h
            obtain ⟨⟨r0, c1⟩, -, h⟩ := bind_ok_inv h
            cases r0 with
            | Err _ =>
              simp only [uncurry_apply_pair, Result.ok.injEq, Prod.mk.injEq] at h
              obtain ⟨-, -, hi⟩ := h
              subst hi
              exact hinv
            | Ok _ =>
              simp only [uncurry_apply_pair] at h
              obtain ⟨count, -, h⟩ := bind_ok_inv h
              obtain ⟨rem, -, h⟩ := bind_ok_inv h
              obtain ⟨rem_div, -, h⟩ := bind_ok_inv h
              split at h
              · simp only [Result.ok.injEq, Prod.mk.injEq] at h
                obtain ⟨-, -, hi⟩ := h
                subst hi
                exact hinv
              · try (obtain ⟨i3, -, h⟩ := bind_ok_inv h)
                split at h
                · simp only [Result.ok.injEq, Prod.mk.injEq] at h
                  obtain ⟨-, -, hi⟩ := h
                  subst hi
                  exact hinv
                · rw [hlp] at h
                  exact readArrayIntoLoop.produced hinv h))
      let mut haves : Array (TSyntax `tactic) := #[]
      for (field, DB, arrInfo?) in cond do
        let f := mkIdent field
        let prodThm := D ++ (`produced).appendAfter ("_" ++ field.toString)
        let invTy ← match arrInfo? with
          | some (_, elemDec) => `(fun v => ∀ e ∈ v.val, Produced $(id elemDec) e)
          | none => `(fun v => Produced $(id DB) v)
        let leafTac ← match arrInfo? with
          | some (rd, _) => `(tactic| (
              simp only [Option.some.injEq] at hv0
              subst hv0
              exact $(id (rd ++ `produced))
                (by rw [← show $(id DB) = $(id rd) from funext fun c => by unfold $(id DB); rfl]; exact ⟨_, _, hd⟩)))
          | none => `(tactic| (
              simp only [Option.some.injEq] at hv0
              subst hv0
              exact ⟨_, _, hd⟩))
        let mut intoLeafTac ← `(tactic| exact hinv v0 hv0)
        for intoFn in intoFns do
          intoLeafTac ← `(tactic| first | $intoLeafTac:tactic | (simp only [Option.some.injEq] at hv0; subst hv0; exact $(id (intoFn ++ `produced)) (hinv _ (by assumption)) hd))
        elabCommand (← `(command|
          set_option Elab.async false in
          set_option maxRecDepth 8192 in
          theorem $(id prodThm) {value : _} (hp : Produced $(id D) value) :
              ∀ v, value.$f = some v → $invTy v := by
            have hsec : ∀ (c c' : codec.Cursor) (m m' : $(id structName)) (r : _),
                (∀ v, m.$f = some v → $invTy v) → $(id SEC) c m = ok (r, c', m') →
                ∀ v, m'.$f = some v → $invTy v := by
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
                         | $leafTac:tactic)
                  | (split at hs <;> first
                      | (obtain ⟨⟨r1, w'⟩, hd, hs⟩ := bind_ok_inv hs
                         cases r1 <;> simp only [uncurry_apply_pair] at hs <;> (try split at hs) <;>
                           simp only [Result.ok.injEq, Prod.mk.injEq] at hs <;> obtain ⟨-, -, hm⟩ := hs <;> subst hm <;>
                           intro v0 hv0 <;> first
                             | exact hinv v0 hv0
                             | $leafTac:tactic)
                      | (obtain ⟨⟨r1, w', ex'⟩, hd, hs⟩ := bind_ok_inv hs
                         cases r1 <;> simp only [uncurry_apply_pair] at hs <;> (try split at hs) <;>
                           simp only [Result.ok.injEq, Prod.mk.injEq] at hs <;> obtain ⟨-, -, hm⟩ := hs <;> subst hm <;>
                           intro v0 hv0 <;> $intoLeafTac:tactic))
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
                (fun p => ∀ v, p.2.1.$f = some v → $invTy v)
                (fun (y : core.result.Result $(id structName) codec.ErrorKind × codec.Cursor) =>
                  ∀ m, y.1 = .Ok m → ∀ v, m.$f = some v → $invTy v)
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
          have A := SecAcc.start $(id L) ($dTerm : $(id structName)) h0
          sec_steps A h $(id decThm) $(id endThm) value))
    if (← getEnv).contains (top ++ `wrote) then
      let extra := (← liftCoreM (collectAxioms (top ++ `wrote))).filter (!MingaProofs.standardAxioms.contains ·)
      unless extra.isEmpty do logError m!"{top ++ `wrote} depends on {extra}"
      logInfo m!"{top}: round trip proved over {secs.size} sections{if cond.isEmpty then m!"" else m!", for values the decoder can return (sections {cond.map (·.1)})"}"
    else logError m!"{top}: no round trip proved"

prove_sectioned_round_trips

end minga_wire
