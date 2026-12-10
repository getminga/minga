module
public import MingaProofs.WireCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false

namespace minga_wire

/-- Closes what the stepper leaves of a writer: facts about lengths. -/
macro "writer_close" : tactic =>
  `(tactic| first
    | (simp_all; done)
    | (simp_all; scalar_tac)
    | (simp_all [alloc.vec.Vec.length]; scalar_tac)
    | (split <;> simp_all <;> scalar_tac)
    | scalar_tac
    | (cases System.Platform.numBits_eq <;> simp_all <;> scalar_tac))

/-! # The byte writers in `minga-wire/src/codec.rs`

A writer grows a `Vec<u8>`. In Rust a vector that cannot grow aborts the process on allocation failure; in the model `push` fails once the vector holds `usize::MAX` bytes. So each writer is proved to return whenever its bytes fit under `usize::MAX`, and to have appended exactly as many bytes as it says. The two length patchers write inside the slice they are given and return on every input. -/

@[step]
theorem codec.write_u16.spec (out : alloc.vec.Vec U8) (value : U16) (h : out.length + 2 ≤ Usize.max) :
    codec.write_u16 out value ⦃ out' => out'.length = out.length + 2 ⦄ := by
  unfold codec.write_u16
  step*
  all_goals writer_close

@[step]
theorem codec.write_u24.spec (out : alloc.vec.Vec U8) (value : U32) (h : out.length + 3 ≤ Usize.max) :
    codec.write_u24 out value ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 3
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_u24
  step*
  all_goals writer_close

@[step]
theorem codec.write_u32.spec (out : alloc.vec.Vec U8) (value : U32) (h : out.length + 4 ≤ Usize.max) :
    codec.write_u32 out value ⦃ out' => out'.length = out.length + 4 ⦄ := by
  unfold codec.write_u32
  step*
  all_goals writer_close

@[step]
theorem codec.write_u64.spec (out : alloc.vec.Vec U8) (value : U64) (h : out.length + 8 ≤ Usize.max) :
    codec.write_u64 out value ⦃ out' => out'.length = out.length + 8 ⦄ := by
  unfold codec.write_u64
  step*

@[step]
theorem codec.write_bytes_loop.spec (out : alloc.vec.Vec U8) (bytes : Slice U8) (index : Usize)
    (hi : index.val ≤ bytes.length) (h : out.length + (bytes.length - index.val) ≤ Usize.max) :
    codec.write_bytes_loop out bytes index ⦃ out' => out'.length = out.length + (bytes.length - index.val) ⦄ := by
  unfold codec.write_bytes_loop
  apply loop.spec_decr_nat (fun (p : alloc.vec.Vec U8 × Usize) => bytes.length - p.2.val)
    (fun p => p.2.val ≤ bytes.length ∧ p.1.length + (bytes.length - p.2.val) = out.length + (bytes.length - index.val))
  · rintro ⟨o, i⟩ ⟨hle, hinv⟩
    unfold codec.write_bytes_loop.body
    simp only at hle hinv
    step*
    all_goals writer_close
  · exact ⟨hi, rfl⟩

@[step]
theorem codec.write_bytes.spec (out : alloc.vec.Vec U8) (bytes : Slice U8) (h : out.length + bytes.length ≤ Usize.max) :
    codec.write_bytes out bytes ⦃ out' => out'.length = out.length + bytes.length ⦄ := by
  unfold codec.write_bytes
  step*

@[step]
theorem codec.write_count_u8.spec (out : alloc.vec.Vec U8) (len : Usize) (h : out.length + 1 ≤ Usize.max) :
    codec.write_count_u8 out len ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 1 ∧ len.val ≤ 255
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_count_u8
  step*
  all_goals writer_close

@[step]
theorem codec.write_count_u16.spec (out : alloc.vec.Vec U8) (len : Usize) (h : out.length + 2 ≤ Usize.max) :
    codec.write_count_u16 out len ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 2 ∧ len.val ≤ 65535
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_count_u16
  step*

@[step]
theorem codec.write_count_u32.spec (out : alloc.vec.Vec U8) (len : Usize) (h : out.length + 4 ≤ Usize.max) :
    codec.write_count_u32 out len ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 4 ∧ len.val ≤ 4294967295
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_count_u32
  step*

@[step]
theorem codec.write_string8.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 1 + bytes.length ≤ Usize.max) :
    codec.write_string8 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 1 + bytes.length
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_string8
  step*

@[step]
theorem codec.write_string16.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 2 + bytes.length ≤ Usize.max) :
    codec.write_string16 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 2 + bytes.length
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_string16
  step*

@[step]
theorem codec.write_string32.spec (out : alloc.vec.Vec U8) (bytes : Slice U8)
    (h : out.length + 4 + bytes.length ≤ Usize.max) :
    codec.write_string32 out bytes ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 4 + bytes.length
      | .Err _ => out' = out ⦄ := by
  unfold codec.write_string32
  step*

/-- **`patch_len16` returns on every slice and every offset**, and leaves the slice the length it was. -/
@[step]
theorem codec.patch_len16.spec (out : Slice U8) («at» : Usize) :
    codec.patch_len16 out «at» ⦃ _ out' => out'.length = out.length ⦄ := by
  unfold codec.patch_len16
  step*
  all_goals writer_close

/-- **`patch_len32` returns on every slice and every offset**, and leaves the slice the length it was. -/
@[step]
theorem codec.patch_len32.spec (out : Slice U8) («at» : Usize) :
    codec.patch_len32 out «at» ⦃ _ out' => out'.length = out.length ⦄ := by
  unfold codec.patch_len32
  step*
  all_goals writer_close

end minga_wire
