module
public import MingaProofs.WireCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false

namespace minga_wire

/-! # Packet framing in `minga-wire/src/framing.rs`

`next_packet` and `split_packets` are proved for every stream and every offset. `next_section` is proved for every cursor. `next_command` and `split_commands` are not proved yet: they call `command_end`, which is not translated (see `Wire/FunsExternal.lean`). -/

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

/-- **`next_section` returns a value on every cursor.** A section it returns is a window of the cursor's bytes that starts where the header ended, and the cursor has moved past it, by at least the three header bytes and never past the end. -/
@[step]
theorem framing.next_section.spec (cursor : codec.Cursor) (wide : Bool) :
    framing.next_section cursor wide ⦃ r cursor' =>
      cursor'.bytes = cursor.bytes ∧
      match r with
      | .Ok (_, sec) => cursor.pos.val + 3 ≤ cursor'.pos.val ∧ cursor'.pos.val ≤ cursor.bytes.length ∧
          sec.pos.val ≤ cursor'.pos.val ∧ sec.bytes.val = cursor.bytes.val.take cursor'.pos.val
      | .Err _ => cursor.pos.val ≤ cursor'.pos.val ∧ cursor'.pos.val ≤ max cursor.pos.val cursor.bytes.length ⦄ := by
  unfold framing.next_section
  step*
  all_goals (simp_all; try scalar_tac)

end minga_wire
