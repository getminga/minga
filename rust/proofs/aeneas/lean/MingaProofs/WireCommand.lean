module
public import MingaProofs.WireHandSections
public meta import MingaProofs.Total
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs
open Lean Meta Elab Command Term

set_option linter.unusedTactic false

namespace minga_wire

/-! # Splitting a packet into commands, and decoding one

`command_end` and `decode_command` dispatch on the opcode byte to every decoder in the crate, so they are proved last. -/

-- `framing_of` and the two name tables.
prove_total minga_wire.generated.opcodes

@[step]
theorem framing.CommandSpan.name.spec (span : framing.CommandSpan) :
    framing.CommandSpan.name span ⦃ _ => True ⦄ := by
  unfold framing.CommandSpan.name
  step*

@[step]
theorem generated.command.fail.spec (opcode : U8) (offset : Usize) (kind : codec.ErrorKind) :
    generated.command.fail opcode offset kind ⦃ _ => True ⦄ := by
  unfold generated.command.fail
  step*

@[step]
theorem generated.command.finish.spec (command : generated.command.Command) (opcode : U8) (body : codec.Cursor) :
    generated.command.finish command opcode body ⦃ _ => True ⦄ := by
  unfold generated.command.finish
  step*

set_option Elab.async false in
set_option maxRecDepth 8192 in
set_option maxHeartbeats 40000000 in
/-- **`command_end` returns a value on every packet and every offset.** When it finds the end of a command, the command's opcode byte is inside the packet and the end is after it, at most at the end of the packet. -/
@[step]
theorem generated.command.command_end.spec (packet : Slice U8) (offset : Usize) :
    generated.command.command_end packet offset ⦃ r =>
      match r with
      | .Ok e => offset.val < packet.length ∧ offset.val < e.val ∧ e.val ≤ packet.length
      | .Err _ => True ⦄ := by
  unfold generated.command.command_end
  total_steps

/-- `prove_command_decoders` proves, for each `decode_<name>_command` wrapper, that it returns a value whenever the opcode byte at `offset` is inside the packet, which `decode_command` has checked by reading it. -/
elab "prove_command_decoders" : command => do
  let fns ← liftTermElabM (translatedFunctions `minga_wire.generated.command)
  let mut failed : Array Name := #[]
  for fn in fns do
    let last := fn.getString!
    if last.startsWith "decode_" && last.endsWith "_command" && last != "decode_command" then
      let f := mkIdent (`_root_ ++ fn)
      let thm := mkIdent (`_root_ ++ fn ++ `spec)
      let saved ← get
      elabCommand (← `(command|
        set_option Elab.async false in
        set_option maxRecDepth 8192 in
        set_option maxHeartbeats 4000000 in
        @[step] theorem $thm (packet : Slice U8) (offset : Usize) (opcode : U8)
            (h : offset.val < packet.length) : $f packet offset opcode ⦃ _ => True ⦄ := by
          unfold $f
          total_steps))
      if (← get).messages.hasErrors && !saved.messages.hasErrors then
        set saved
        failed := failed.push fn
  unless failed.isEmpty do logError m!"could not prove that {failed} never panic"

prove_command_decoders

set_option Elab.async false in
set_option maxRecDepth 8192 in
set_option maxHeartbeats 40000000 in
/-- **`decode_command` returns a value on every packet and every offset.** -/
@[step]
theorem generated.command.decode_command.spec (packet : Slice U8) (offset : Usize) :
    generated.command.decode_command packet offset ⦃ _ => True ⦄ := by
  unfold generated.command.decode_command
  -- `step` cannot take the first read here: the rest of the function, a call per opcode, is more than its simplifier gets through.
  refine WP.spec_bind (codec.Cursor.read_u8.spec _) ?_
  rintro ⟨r, c1⟩ ⟨-, hr⟩
  rw [Aeneas.Std.uncurry_apply_pair]
  split
  · have h : offset.val < packet.length := by simp_all
    byte_cases <;> (reduce_match; total_steps)
  · total_steps

/-- **`next_command` returns a value on every packet and every offset**, and a command it returns starts at `offset`, is at least its opcode byte long, and ends inside the packet. -/
@[step]
theorem framing.next_command.spec (packet : Slice U8) (offset : Usize) :
    framing.next_command packet offset ⦃ r =>
      match r with
      | .Ok span => span.start = offset ∧ span.start.val < span.end.val ∧ span.end.val ≤ packet.length
      | .Err _ => True ⦄ := by
  unfold framing.next_command
  step*

/-- Every command in `commands` is at least one byte long and lies inside a packet of `n` bytes. -/
abbrev framing.CommandsInside (commands : List framing.CommandSpan) (n : Nat) : Prop :=
  ∀ span ∈ commands, span.start.val < span.end.val ∧ span.end.val ≤ n

/-- The loop of `split_commands`. Each command takes at least its opcode byte, so the list is never longer than the offset, which is what keeps `push` inside the vector's capacity. -/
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
  · rintro ⟨ps, off⟩ ⟨hl, hi⟩
    unfold framing.split_commands_loop.body
    step*
    all_goals (simp_all; try scalar_tac)
    refine ⟨by scalar_tac, ?_, by scalar_tac⟩
    intro sp hsp
    rcases List.mem_append.mp hsp with h | h
    · exact hi sp h
    · rw [List.mem_singleton.mp h]
      scalar_tac
  · exact ⟨hlen, hin⟩

/-- **`split_commands` returns a value on every packet, and every command it returns is inside the packet.** -/
theorem framing.split_commands.spec (packet : Slice U8) :
    framing.split_commands packet ⦃ r =>
      match r with
      | .Ok commands => framing.CommandsInside commands.val packet.length
      | .Err _ => True ⦄ := by
  unfold framing.split_commands
  step*
  all_goals (simp_all [framing.CommandsInside])

-- What is left of the framing module: `Framing::header_len`.
prove_total minga_wire.framing

end minga_wire
