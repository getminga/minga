module
public import MingaProofs.WireCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false

namespace minga_wire

/-! # Packet framing in `minga-wire/src/framing.rs`

`next_packet` and `split_packets` are proved for every stream and every offset. `next_section`, the section skippers and `known_end` are proved for every cursor and every offset. `next_command` and `split_commands` are in `WireCommand.lean`, after the decoders `command_end` calls. -/

@[step]
theorem framing.MAX_PACKET_BYTES.spec :
    framing.MAX_PACKET_BYTES ⦃ n => n.val = 64 * 1024 * 1024 ⦄ := by
  unfold framing.MAX_PACKET_BYTES
  step*

/-- **`next_packet` returns a value on every input, and a packet it returns is inside the stream.** The packet body starts four bytes after `offset`, ends at or before the end of the stream, and is at most 64 MiB. -/
@[step]
theorem framing.next_packet.spec (stream : Slice U8) (offset : Usize) :
    framing.next_packet stream offset ⦃ r =>
      match r with
      | .Ok span => span.start.val = offset.val + 4 ∧ span.start.val ≤ span.end.val ∧
          span.end.val ≤ stream.length ∧ span.end.val - span.start.val ≤ 64 * 1024 * 1024
      | .Err _ => True ⦄ := by
  unfold framing.next_packet
  step*
  all_goals (try (split <;> step*))
  all_goals (simp_all; try scalar_tac)

/-- Every packet in `packets` lies inside a stream of `n` bytes. -/
abbrev framing.PacketsInside (packets : List framing.PacketSpan) (n : Nat) : Prop :=
  ∀ span ∈ packets, span.start.val ≤ span.end.val ∧ span.end.val ≤ n

/-- The loop of `split_packets`. Each packet takes at least its four-byte prefix, so the list is never longer than the offset, which is what keeps `push` inside the vector's capacity. -/
@[step]
theorem framing.split_packets_loop.spec (stream : Slice U8)
    (packets : alloc.vec.Vec framing.PacketSpan) (offset : Usize)
    (hlen : packets.length ≤ offset.val) (hin : framing.PacketsInside packets.val stream.length) :
    framing.split_packets_loop stream packets offset ⦃ r =>
      match r with
      | .Ok out => framing.PacketsInside out.val stream.length
      | .Err _ => True ⦄ := by
  unfold framing.split_packets_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec framing.PacketSpan × Usize) => stream.length - p.2.val)
    (fun p => p.1.length ≤ p.2.val ∧ framing.PacketsInside p.1.val stream.length)
  · rintro ⟨ps, off⟩ ⟨hl, hi⟩
    unfold framing.split_packets_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
    refine ⟨by scalar_tac, ?_, by scalar_tac⟩
    intro sp hsp
    rcases List.mem_append.mp hsp with h | h
    · exact hi sp h
    · rw [List.mem_singleton.mp h]
      scalar_tac
  · exact ⟨hlen, hin⟩

/-- **`split_packets` returns a value on every stream, and every packet it returns is inside the stream.** -/
theorem framing.split_packets.spec (stream : Slice U8) :
    framing.split_packets stream ⦃ r =>
      match r with
      | .Ok packets => framing.PacketsInside packets.val stream.length
      | .Err _ => True ⦄ := by
  unfold framing.split_packets
  step*
  all_goals (simp_all [framing.PacketsInside])

/-- **`next_section` returns a value on every cursor.** A section it returns is a window of the cursor's bytes that starts where the header ended, at least three bytes on, and the cursor has moved past it and never past the end. -/
@[step]
theorem framing.next_section.spec (cursor : codec.Cursor) (wide : Bool) :
    framing.next_section cursor wide ⦃ r cursor' =>
      cursor'.bytes = cursor.bytes ∧
      match r with
      | .Ok (_, sec) => cursor.pos.val + 3 ≤ sec.pos.val ∧ cursor'.pos.val ≤ cursor.bytes.length ∧
          sec.pos.val ≤ cursor'.pos.val ∧ sec.bytes.val = cursor.bytes.val.take cursor'.pos.val
      | .Err _ => cursor.pos.val ≤ cursor'.pos.val ∧ cursor'.pos.val ≤ max cursor.pos.val cursor.bytes.length ⦄ := by
  unfold framing.next_section
  step*
  all_goals (simp_all; try scalar_tac)

/-! ## Skipping a command whose framing gives its size -/

/-- Closes a goal about where a skipper left its cursor, taking the `Ok` and `Err` cases of a result that is still unknown. -/
macro "skipped_close" : tactic =>
  `(tactic| first
    | (simp_all; done)
    | (simp_all; scalar_tac)
    | (simp_all; split <;> simp_all <;> scalar_tac)
    | (split <;> simp_all <;> scalar_tac))

/-- What a skipper promises: it leaves the bytes alone and never moves the cursor past the end unless it started there, and when it returns `Ok` the cursor has moved forward. -/
@[simp, scalar_tac_simps]
abbrev codec.Cursor.Skipped (c c' : codec.Cursor) (r : core.result.Result Unit codec.ErrorKind) : Prop :=
  c'.bytes = c.bytes ∧ c'.pos.val ≤ max c.pos.val c.bytes.length ∧
  match r with
  | .Ok _ => c.pos.val ≤ c'.pos.val
  | .Err _ => True

@[step]
theorem framing.skip_section.spec (cursor : codec.Cursor) (wide : Bool) :
    framing.skip_section cursor wide ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_section
  step*
  all_goals skipped_close

/-- The loop of `skip_sections`. The counter is a `u8` below `count`, so it cannot overflow. -/
@[step]
theorem framing.skip_sections_loop.spec (cursor : codec.Cursor) (wide : Bool) (count index : U8) :
    framing.skip_sections_loop cursor wide count index ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_sections_loop
  apply loop.spec_decr_nat (fun (p : codec.Cursor × U8) => count.val - p.2.val)
    (fun p => p.1.bytes = cursor.bytes ∧ cursor.pos.val ≤ p.1.pos.val ∧
      p.1.pos.val ≤ max cursor.pos.val cursor.bytes.length)
  · rintro ⟨c, i⟩ ⟨hb, hlo, hhi⟩
    unfold framing.skip_sections_loop.body
    step*
    all_goals skipped_close
  · simp

@[step]
theorem framing.skip_sections.spec (cursor : codec.Cursor) (wide : Bool) :
    framing.skip_sections cursor wide ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_sections
  step*
  all_goals skipped_close

/-- The bytes a framing puts before the body, opcode included: what `Framing::header_len` returns. -/
@[simp, scalar_tac_simps]
def framing.Framing.headerBytes : framing.Framing → Nat
  | .Len16 => 3
  | .Len32 => 5
  | _ => 1

@[step]
theorem framing.skip_body.spec (cursor : codec.Cursor) (shape : framing.Framing) :
    framing.skip_body cursor shape ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ∧
      match r with
      | .Ok _ => cursor.pos.val + shape.headerBytes ≤ cursor'.pos.val + 1
      | .Err _ => True ⦄ := by
  unfold framing.skip_body
  cases shape <;> simp only
  all_goals (try (split <;> step*))
  all_goals (try step*)
  all_goals skipped_close

/-- **`known_end` returns a value on every packet, offset, opcode and framing.** An end it returns is past the opcode byte and past the length the framing puts after it, and inside the packet whenever the opcode byte is. -/
@[step]
theorem framing.known_end.spec (packet : Slice U8) (offset : Usize) (opcode : U8) (shape : framing.Framing) :
    framing.known_end packet offset opcode shape ⦃ r =>
      match r with
      | .Ok e => offset.val + 1 ≤ e.val ∧ offset.val + shape.headerBytes ≤ e.val ∧
          e.val ≤ max (offset.val + 1) packet.length
      | .Err _ => True ⦄ := by
  unfold framing.known_end
  step*

end minga_wire
