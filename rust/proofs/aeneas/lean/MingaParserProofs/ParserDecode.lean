module
public import MingaParserProofs.ParserCodec
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

namespace minga_parser_core

/-! # Command decoding proofs for `minga-parser-core/src/decode.rs`

Every owned decoder and loop in `decode.rs` is proved to return a value on every input without panicking, indexing out of bounds, or overflowing. On `Ok`, each field/command decoder preserves `cursor.bytes`, keeps `cursor.pos ≤ max cursor.pos bytes.length`, and never moves `pos` backward. `decode_command_at` returns a strictly increasing `end_offset ≤ packet.length`, which guarantees `decode_packet_loop` terminates. -/

/-- Cursor postcondition for decoders: `bytes` is unchanged, `pos` stays within bounds, and on `Ok`, `pos` advances by at least `minAdvance`. -/
@[simp, scalar_tac_simps]
abbrev codec.Cursor.Decoded {T : Type} (c c' : codec.Cursor)
    (r : core.result.Result T codec.ErrorKind) (minAdvance : Nat := 0) : Prop :=
  c'.bytes = c.bytes ∧ c'.pos.val ≤ max c.pos.val c.bytes.length ∧
  match r with
  | .Ok _ => c.pos.val + minAdvance ≤ c'.pos.val
  | .Err _ => True

@[step]
theorem decode.read_be_u32.spec (bytes : Slice U8) (off : Usize) (h : off.val + 4 ≤ bytes.length) :
    decode.read_be_u32 bytes off ⦃ _ => True ⦄ := by
  unfold decode.read_be_u32
  step*

@[step]
theorem decode.decode_textobject_direction.spec (cursor : codec.Cursor) :
    decode.decode_textobject_direction cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 1 ⦄ := by
  unfold decode.decode_textobject_direction
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_textobject_kind.spec (cursor : codec.Cursor) :
    decode.decode_textobject_kind cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 1 ⦄ := by
  unfold decode.decode_textobject_kind
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_structural_nav_action.spec (cursor : codec.Cursor) :
    decode.decode_structural_nav_action cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 1 ⦄ := by
  unfold decode.decode_structural_nav_action
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_edit_delta.spec (cursor : codec.Cursor) :
    decode.decode_edit_delta cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 40 ⦄ := by
  unfold decode.decode_edit_delta
  have h0 : (0 : Nat) + 4 ≤ 36 := by omega
  have h4 : (4 : Nat) + 4 ≤ 36 := by omega
  have h8 : (8 : Nat) + 4 ≤ 36 := by omega
  have h12 : (12 : Nat) + 4 ≤ 36 := by omega
  have h16 : (16 : Nat) + 4 ≤ 36 := by omega
  have h20 : (20 : Nat) + 4 ≤ 36 := by omega
  have h24 : (24 : Nat) + 4 ≤ 36 := by omega
  have h28 : (28 : Nat) + 4 ≤ 36 := by omega
  have h32 : (32 : Nat) + 4 ≤ 36 := by omega
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_edit_buffer_loop.spec (cursor : codec.Cursor) (buffer_id version : U32)
    (count : Usize) (edits : alloc.vec.Vec types.EditDelta) (index : Usize)
    (hidx : index.val ≤ count.val) (hedits : edits.length = index.val) :
    decode.decode_edit_buffer_loop cursor buffer_id version count edits index ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_edit_buffer_loop
  apply loop.spec_decr_nat
    (fun (p : codec.Cursor × alloc.vec.Vec types.EditDelta × Usize) => count.val - p.2.2.val)
    (fun p => p.1.bytes = cursor.bytes ∧ p.1.pos.val ≤ max cursor.pos.val cursor.bytes.length ∧
      cursor.pos.val ≤ p.1.pos.val ∧ p.2.2.val ≤ count.val ∧ p.2.1.length = p.2.2.val)
  · rintro ⟨cur, eds, idx⟩ ⟨hbytes, hmax, hpos, hle, hl⟩
    unfold decode.decode_edit_buffer_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
  · exact ⟨rfl, le_max_left _ _, le_rfl, hidx, hedits⟩

@[step]
theorem decode.decode_edit_buffer.spec (cursor : codec.Cursor) :
    decode.decode_edit_buffer cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_edit_buffer
  have hmin : types.EDIT_DELTA_MIN_BYTES.val = 40 := by simp [global_simps]
  step*
  all_goals (try cases r)
  all_goals simp_all [codec.Cursor.Decoded]
  all_goals first | exact Or.inr (by omega) | exact Or.inl (by omega) | omega

@[step]
theorem decode.decode_prepare_language.spec (cursor : codec.Cursor) :
    decode.decode_prepare_language cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_prepare_language
  step*

@[step]
theorem decode.decode_set_budget.spec (cursor : codec.Cursor) :
    decode.decode_set_budget cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_budget
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_request_document_symbols.spec (cursor : codec.Cursor) :
    decode.decode_request_document_symbols cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_document_symbols
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_request_textobject_target.spec (cursor : codec.Cursor) :
    decode.decode_request_textobject_target cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_textobject_target
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_request_structural_nav.spec (cursor : codec.Cursor) :
    decode.decode_request_structural_nav cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_structural_nav
  step*
  all_goals (simp_all; try scalar_tac)

set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

def decode.ancestorChainWord (bytes : Slice U8) (offset : Nat) : BitVec 32 :=
  (BitVec.fromBEBytes
    [(bytes.val.drop offset).head!.bv, (bytes.val.drop (offset + 1)).head!.bv,
      (bytes.val.drop (offset + 2)).head!.bv, (bytes.val.drop (offset + 3)).head!.bv]).cast (by simp)

@[step]
theorem decode.decode_request_ancestor_chain.spec (cursor : codec.Cursor) :
    decode.decode_request_ancestor_chain cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r ∧
      match r with
      | .Ok (.RequestAncestorChain req) =>
          cursor'.pos.val = cursor.pos.val + 16 ∧
          req.buffer_id.bv = decode.ancestorChainWord cursor.bytes cursor.pos.val ∧
          req.request_id.bv = decode.ancestorChainWord cursor.bytes (cursor.pos.val + 4) ∧
          req.row.bv = decode.ancestorChainWord cursor.bytes (cursor.pos.val + 8) ∧
          req.col.bv = decode.ancestorChainWord cursor.bytes (cursor.pos.val + 12)
      | .Ok _ => False
      | .Err e => codec.Cursor.ShortRead cursor cursor' e 16 ⦄ := by
  unfold decode.decode_request_ancestor_chain
  step*
  all_goals (simp_all [decode.ancestorChainWord, Nat.add_assoc] <;> try omega)
  obtain ⟨_, hpos1, _⟩ := r_post1
  obtain ⟨_, hpos2, _⟩ := r1_post1
  obtain ⟨_, hpos3, _⟩ := r2_post1
  rw [r_post, r1_post, r2_post, hpos1, hpos2, hpos3]
  exact ⟨rfl, rfl, rfl⟩

theorem decode.decode_command_body.ancestor_chain (cursor : codec.Cursor) :
    decode.decode_command_body cursor 0x47#u8 = decode.decode_request_ancestor_chain cursor := by rfl

}

@[step]
theorem decode.decode_request_match_item.spec (cursor : codec.Cursor) :
    decode.decode_request_match_item cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_match_item
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_close_buffer.spec (cursor : codec.Cursor) :
    decode.decode_close_buffer cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_close_buffer
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_request_textobject.spec (cursor : codec.Cursor) :
    decode.decode_request_textobject cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_textobject
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_request_indent.spec (cursor : codec.Cursor) :
    decode.decode_request_indent cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_request_indent
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_query_language_at.spec (cursor : codec.Cursor) :
    decode.decode_query_language_at cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_query_language_at
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_load_grammar.spec (cursor : codec.Cursor) :
    decode.decode_load_grammar cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_load_grammar
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_buffer_query.spec (cursor : codec.Cursor) :
    decode.decode_buffer_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_buffer_query
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_set_tags_query.spec (cursor : codec.Cursor) :
    decode.decode_set_tags_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_tags_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_set_textobject_query.spec (cursor : codec.Cursor) :
    decode.decode_set_textobject_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_textobject_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_set_indent_query.spec (cursor : codec.Cursor) :
    decode.decode_set_indent_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_indent_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_set_fold_query.spec (cursor : codec.Cursor) :
    decode.decode_set_fold_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_fold_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_set_injection_query.spec (cursor : codec.Cursor) :
    decode.decode_set_injection_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_injection_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_set_highlight_query.spec (cursor : codec.Cursor) :
    decode.decode_set_highlight_query cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_highlight_query
  step*
  all_goals (try rcases v with ⟨buffer_id, query⟩ <;> simp_all)

@[step]
theorem decode.decode_parse_buffer.spec (cursor : codec.Cursor) :
    decode.decode_parse_buffer cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_parse_buffer
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_set_language.spec (cursor : codec.Cursor) :
    decode.decode_set_language cursor ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_set_language
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem decode.decode_command_body.spec (cursor : codec.Cursor) (opcode : U8)
    (hpos : 1 ≤ cursor.pos.val) :
    decode.decode_command_body cursor opcode ⦃ r cursor' =>
      codec.Cursor.Decoded cursor cursor' r 0 ⦄ := by
  unfold decode.decode_command_body
  split
  all_goals (step*; all_goals (simp_all; try scalar_tac))

@[step]
theorem decode.decode_command_at.spec (packet : Slice U8) (offset : Usize) :
    decode.decode_command_at packet offset ⦃ r =>
      match r with
      | .Ok (_, end_off) => offset.val < end_off.val ∧ end_off.val ≤ packet.length
      | .Err _ => True ⦄ := by
  unfold decode.decode_command_at
  step*
  have hlt : offset.val < packet.length := by
    rw [‹o = some op›] at o_post1
    exact o_post1
  have hmax : max i.val packet.length = packet.length := Nat.max_eq_right (by omega)
  simp_all

@[step]
theorem decode.decode_command.spec (packet : Slice U8) :
    decode.decode_command packet ⦃ _ => True ⦄ := by
  unfold decode.decode_command
  step*
  · rcases v with ⟨cmd, «end»⟩
    step*

@[step]
theorem decode.decode_packet_loop.spec (packet : Slice U8)
    (commands : alloc.vec.Vec types.ParserCommand) (offset : Usize)
    (hlen : commands.length ≤ offset.val) :
    decode.decode_packet_loop packet commands offset ⦃ _ => True ⦄ := by
  unfold decode.decode_packet_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec types.ParserCommand × Usize) => packet.length - p.2.val)
    (fun p => p.1.length ≤ p.2.val)
  · rintro ⟨cmds, off⟩ hl
    unfold decode.decode_packet_loop.body
    step*
    · rcases v with ⟨cmd, next_offset⟩
      step*
      have hlen1 : commands1.length = cmds.length + 1 := by simp_all
      simp_all
      omega
  · exact hlen

@[step]
theorem decode.decode_packet.spec (packet : Slice U8) :
    decode.decode_packet packet ⦃ _ => True ⦄ := by
  unfold decode.decode_packet
  step*

end minga_parser_core
