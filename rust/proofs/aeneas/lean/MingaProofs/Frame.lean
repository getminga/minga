module
public import MingaProofs.Codec
@[expose] public section
open Aeneas Aeneas.Std Result

namespace minga_proof_trial

/-- What `decode_begin_frame` accepts: exactly 13 bytes, opcode 0x10, then three big-endian `u32`s.
It refuses everything else with an error value, never a panic. -/
@[step]
theorem frame.decode_begin_frame.spec (bytes : Slice U8) :
    frame.decode_begin_frame bytes ⦃ r =>
      match r with
      | .Ok m =>
          bytes.length = 13 ∧ bytes.val[0]! = frame.OP_BEGIN_FRAME ∧
          m.frame_seq.bv = be32 bytes.val[1]! bytes.val[2]! bytes.val[3]! bytes.val[4]! ∧
          m.base_frame_seq.bv = be32 bytes.val[5]! bytes.val[6]! bytes.val[7]! bytes.val[8]! ∧
          m.generation.bv = be32 bytes.val[9]! bytes.val[10]! bytes.val[11]! bytes.val[12]!
      | .Err _ => ¬ (bytes.length = 13 ∧ bytes.val[0]! = frame.OP_BEGIN_FRAME) ⦄ := by
  unfold frame.decode_begin_frame
  step*


/-- `encode_begin_frame` appends the opcode and the three fields in big-endian order. -/
@[step]
theorem frame.encode_begin_frame.spec (m : frame.BeginFrame) (out : alloc.vec.Vec U8)
    (h : out.length + 13 ≤ Usize.max) :
    frame.encode_begin_frame m out ⦃ out' =>
      ∃ f b g, Be32Bytes f m.frame_seq ∧ Be32Bytes b m.base_frame_seq ∧ Be32Bytes g m.generation ∧
        out'.val = out.val ++ [frame.OP_BEGIN_FRAME] ++ f ++ b ++ g ⦄ := by
  unfold frame.encode_begin_frame
  step as ⟨out1, h1⟩
  step as ⟨out2, f, hf, h2⟩
  · simp [h1]; scalar_tac
  step as ⟨out3, b, hb, h3⟩
  · simp [h1, h2, hf.length]; scalar_tac
  step as ⟨out4, g, hg, h4⟩
  · simp [h1, h2, h3, hf.length, hb.length]; scalar_tac
  exact ⟨f, b, g, hf, hb, hg, by simp [h1, h2, h3, h4]⟩

/-! ## The two properties the trial set out to prove -/

/-- **Decoding never panics or reads past the end.** For every byte slice, of any length and
content, `decode_begin_frame` returns a value (`Ok` or `Err`). In the Aeneas model a slice index
past the end, an arithmetic overflow and a panic all make a function `fail`, and a `spec` holds only
of a computation that returns `ok`, so this rules out all three. -/
theorem frame.decode_begin_frame.never_panics (bytes : Slice U8) :
    frame.decode_begin_frame bytes ⦃ _ => True ⦄ :=
  WP.spec_mono (frame.decode_begin_frame.spec bytes) (fun _ _ => trivial)

/-- **Decoding an encoded message returns the same message.** Encoding into a fresh `Vec` and
decoding the bytes (the slice the `Vec` derefs to) gives back `Ok m`. -/
theorem frame.begin_frame_roundtrip (m : frame.BeginFrame) :
    (do
      let out ← frame.encode_begin_frame m (alloc.vec.Vec.new U8)
      frame.decode_begin_frame out.slice) ⦃ r => r = .Ok m ⦄ := by
  apply WP.spec_bind (frame.encode_begin_frame.spec m _ (by simp; scalar_tac))
  rintro out ⟨f, b, g, ⟨f0, f1, f2, f3, rfl, hf⟩, ⟨b0, b1, b2, b3, rfl, hb⟩,
    ⟨g0, g1, g2, g3, rfl, hg⟩, hout⟩
  have hv : out.slice.val =
      [frame.OP_BEGIN_FRAME, f0, f1, f2, f3, b0, b1, b2, b3, g0, g1, g2, g3] := by
    have h0 : (alloc.vec.Vec.new U8).val = [] := by simp
    simp only [alloc.vec.Vec.val] at hout h0
    simpa [h0] using hout
  apply WP.spec_mono (frame.decode_begin_frame.spec out.slice)
  intro r hr
  cases r with
  | Ok m' =>
    simp only [hv] at hr
    obtain ⟨_, _, h1, h2, h3⟩ := hr
    simp at h1 h2 h3
    cases m; cases m'
    simp only at hf hb hg h1 h2 h3 ⊢
    simp [UScalar.eq_equiv_bv_eq, h1, h2, h3, hf, hb, hg]
  | Err e =>
    simp [hv] at hr

end minga_proof_trial
