module
public import MingaParserProofs.ParserCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

namespace minga_parser_core

/-! # Packet4 and command framing in `minga-parser-core/src/framing.rs`

`next_packet` and `split_packets` are proved for every stream and offset. Every `skip_*` command-body skipper is proved, and `next_command` and `split_commands` are proved for every packet and offset. -/

@[step]
theorem framing.MAX_PACKET_BYTES.spec :
    framing.MAX_PACKET_BYTES ⦃ n => n.val = 64 * 1024 * 1024 ⦄ := by
  unfold framing.MAX_PACKET_BYTES
  step*

@[step]
theorem framing.next_packet.spec (stream : Slice U8) (offset : Usize) :
    framing.next_packet stream offset ⦃ r =>
      match r with
      | .Ok span => span.start.val = offset.val + 4 ∧ span.start.val ≤ span.end.val ∧
          span.end.val ≤ stream.length ∧ span.end.val - span.start.val ≤ 64 * 1024 * 1024
      | .Err _ => True ⦄ := by
  unfold framing.next_packet
  step*
  all_goals (simp_all; try scalar_tac)

/-- Every packet in `packets` lies inside a stream of `n` bytes and is at most 64 MiB. -/
abbrev framing.PacketsInside (packets : List framing.PacketSpan) (n : Nat) : Prop :=
  ∀ span ∈ packets, span.start.val ≤ span.end.val ∧ span.end.val ≤ n ∧
    span.end.val - span.start.val ≤ 64 * 1024 * 1024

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
    · refine ⟨by scalar_tac, ?_, by scalar_tac⟩
      intro sp hsp
      have hmem : sp ∈ ps.val ∨ sp = span := by simp_all [List.mem_append]
      rcases hmem with h | rfl
      · exact hi sp h
      · refine ⟨by scalar_tac, by scalar_tac, by scalar_tac⟩
  · exact ⟨hlen, hin⟩

@[step]
theorem framing.split_packets.spec (stream : Slice U8) :
    framing.split_packets stream ⦃ r =>
      match r with
      | .Ok packets => framing.PacketsInside packets.val stream.length
      | .Err _ => True ⦄ := by
  unfold framing.split_packets
  step*
  all_goals (simp_all [framing.PacketsInside])

@[simp, scalar_tac_simps]
abbrev codec.Cursor.Skipped (c c' : codec.Cursor) (r : core.result.Result Unit codec.ErrorKind) : Prop :=
  c'.bytes = c.bytes ∧ c'.pos.val ≤ max c.pos.val c.bytes.length ∧
  match r with
  | .Ok _ => c.pos.val ≤ c'.pos.val
  | .Err _ => True

@[step]
theorem framing.skip_str16.spec (cursor : codec.Cursor) :
    framing.skip_str16 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_str16
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

@[step]
theorem framing.skip_two_str16.spec (cursor : codec.Cursor) :
    framing.skip_two_str16 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_two_str16
  step*
  all_goals (try cases r)
  all_goals first
    | (simp_all [le_max_iff]; done)
    | (simp_all [le_max_iff]; refine ⟨?_, ?_⟩ <;> omega)
    | (simp_all [le_max_iff]; omega)

@[step]
theorem framing.skip_u32_then_str16.spec (cursor : codec.Cursor) :
    framing.skip_u32_then_str16 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_u32_then_str16
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

@[step]
theorem framing.skip_u32_then_str32.spec (cursor : codec.Cursor) :
    framing.skip_u32_then_str32 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_u32_then_str32
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

@[step]
theorem framing.skip_u32_u32_then_str32.spec (cursor : codec.Cursor) :
    framing.skip_u32_u32_then_str32 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_u32_u32_then_str32
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

@[step]
theorem framing.skip_four_u32_then_str16.spec (cursor : codec.Cursor) :
    framing.skip_four_u32_then_str16 cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_four_u32_then_str16
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

@[step]
theorem framing.skip_one_edit_delta.spec (cursor : codec.Cursor) :
    framing.skip_one_edit_delta cursor ⦃ r cursor' =>
      codec.Cursor.Skipped cursor cursor' r ∧
      match r with
      | .Ok _ => cursor.pos.val + 40 ≤ cursor'.pos.val ∧ cursor'.pos.val ≤ cursor.bytes.length
      | .Err _ => True ⦄ := by
  unfold framing.skip_one_edit_delta
  step*
  all_goals (try cases r)
  all_goals first
    | (simp_all; done)
    | (simp_all; exact Or.inr (by omega))
    | (simp_all; omega)

@[step]
theorem framing.skip_edit_buffer_body_loop.spec (cursor : codec.Cursor) (edit_count index : Usize) :
    framing.skip_edit_buffer_body_loop cursor edit_count index ⦃ r cursor' =>
      codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_edit_buffer_body_loop
  apply loop.spec_decr_nat
    (fun (p : codec.Cursor × Usize) => edit_count.val - p.2.val)
    (fun p => p.1.bytes = cursor.bytes ∧ cursor.pos.val ≤ p.1.pos.val ∧
      p.1.pos.val ≤ max cursor.pos.val cursor.bytes.length)
  · rintro ⟨c, idx⟩ ⟨hb, hlo, hhi⟩
    simp only at hb hlo hhi
    unfold framing.skip_edit_buffer_body_loop.body
    step*
    all_goals first | (simp_all; done) | (simp_all; omega)
  · exact ⟨rfl, le_rfl, le_max_left _ _⟩

@[step]
theorem framing.skip_edit_buffer_body.spec (cursor : codec.Cursor) :
    framing.skip_edit_buffer_body cursor ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_edit_buffer_body
  have hm : types.EDIT_DELTA_MIN_BYTES.val = 40 := by simp [global_simps]
  step*
  all_goals (try cases r)
  all_goals first | (simp_all; done) | (simp_all; exact Or.inr (by omega)) | (simp_all; omega)

set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

theorem framing.skip_command_body.ancestor_chain (cursor : codec.Cursor) :
    framing.skip_command_body cursor 0x47#u8 = codec.Cursor.skip cursor 16#usize := by rfl

}

@[step]
theorem framing.skip_command_body.spec (cursor : codec.Cursor) (opcode : U8) (hpos : 1 ≤ cursor.pos.val) :
    framing.skip_command_body cursor opcode ⦃ r cursor' => codec.Cursor.Skipped cursor cursor' r ⦄ := by
  unfold framing.skip_command_body
  split <;> (step*; all_goals (try cases r) <;>
    all_goals first | (simp_all [codec.Cursor.Skipped]; done) | (simp_all [codec.Cursor.Skipped]; exact Or.inl (by omega)) | (simp_all [codec.Cursor.Skipped]; exact Or.inr (by omega)) | (simp_all [codec.Cursor.Skipped]; omega))

@[step]
theorem framing.next_command.spec (packet : Slice U8) (offset : Usize) :
    framing.next_command packet offset ⦃ r =>
      match r with
      | .Ok span => span.start = offset ∧ span.start.val < span.end.val ∧ span.end.val ≤ packet.length
      | .Err _ => True ⦄ := by
  unfold framing.next_command
  step*
  have hlt : offset.val < packet.length := by
    rw [‹o = some op›] at o_post1
    exact o_post1
  have hmax : max i.val packet.length = packet.length := Nat.max_eq_right (by omega)
  simp_all

/-- Every command in `commands` is at least one byte long and lies inside a packet of `n` bytes. -/
abbrev framing.CommandsInside (commands : List framing.CommandSpan) (n : Nat) : Prop :=
  ∀ span ∈ commands, span.start.val < span.end.val ∧ span.end.val ≤ n

@[step]
theorem framing.split_commands_loop.spec (packet : Slice U8)
    (commands : alloc.vec.Vec framing.CommandSpan) (offset : Usize)
    (hlen : commands.length ≤ offset.val) (hin : framing.CommandsInside commands.val packet.length) :
    framing.split_commands_loop packet commands offset ⦃ r =>
      match r with
      | .Ok out => framing.CommandsInside out.val packet.length
      | .Err _ => True ⦄ := by
  unfold framing.split_commands_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec framing.CommandSpan × Usize) => packet.length - p.2.val)
    (fun p => p.1.length ≤ p.2.val ∧ framing.CommandsInside p.1.val packet.length)
  · rintro ⟨cs, off⟩ ⟨hl, hi⟩
    unfold framing.split_commands_loop.body
    step*
    · refine ⟨by scalar_tac, ?_, by scalar_tac⟩
      intro sp hsp
      have hmem : sp ∈ cs.val ∨ sp = span := by simp_all [List.mem_append]
      rcases hmem with h | rfl
      · exact hi sp h
      · scalar_tac
  · exact ⟨hlen, hin⟩

@[step]
theorem framing.split_commands.spec (packet : Slice U8) :
    framing.split_commands packet ⦃ r =>
      match r with
      | .Ok commands => framing.CommandsInside commands.val packet.length
      | .Err _ => True ⦄ := by
  unfold framing.split_commands
  step*
  all_goals (simp_all [framing.CommandsInside])

end minga_parser_core
