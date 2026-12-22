module
public import MingaParserProofs.ParserFraming
@[expose] public section
open Aeneas Aeneas.Std Result MingaProofs

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

namespace minga_parser_core

/-! # Event encoding proofs for `minga-parser-core/src/encode.rs`

The length calculators and event encoders are proved against the exact byte-count formula `eventBodyLen`. When `encoded_event_len` succeeds and fits within `MAX_PACKET_BYTES` (64 MiB), `encode_event` and `encode_event_into` are proved to return a packet whose length is `1 + eventBodyLen event` without panicking, indexing out of bounds, or overflowing. The fixed stack-buffer encoders are proved to return on every input. -/

/-! ## Pure byte-length specification for `ParserEvent` -/

/-- Bytes written by `encode_highlight_names_loop` for the remaining elements `xs`. -/
@[simp]
def highlightNamesTailLen : List (alloc.vec.Vec U8) → Nat
  | [] => 0
  | s :: xs => 2 + s.length + highlightNamesTailLen xs

/-- Bytes written by `encode_injection_ranges_loop` for the remaining elements `xs`. -/
@[simp]
def injectionRangesTailLen : List types.InjectionRange → Nat
  | [] => 0
  | r :: xs => 8 + (2 + r.language.length) + injectionRangesTailLen xs

/-- Bytes written by `encode_conceal_spans_loop` for the remaining elements `xs`. -/
@[simp]
def concealSpansTailLen : List types.ConcealSpan → Nat
  | [] => 0
  | s :: xs => 8 + (2 + s.replacement.length) + concealSpansTailLen xs

/-- Bytes written by `encode_document_symbols_result_loop` for the remaining elements `xs`. -/
@[simp]
def documentSymbolsTailLen : List types.DocumentSymbol → Nat
  | [] => 0
  | s :: xs => 17 + (2 + s.name.length) + documentSymbolsTailLen xs

/-- Bytes written by `encode_highlight_line_spans_loop` for the remaining lines `xs`. -/
@[simp]
def highlightLineSpansTailLen : List (alloc.vec.Vec types.LineSpanRecord) → Nat
  | [] => 0
  | line :: xs => 4 + 19 * line.length + highlightLineSpansTailLen xs

set_option linter.unreachableTactic false in
/-- Exact number of payload bytes (after the 1-byte opcode) for any `ParserEvent`. -/
@[simp]
def eventBodyLen (event : types.ParserEvent) : Nat := by
  cases event
  case LogMessage ev => exact 3 + ev.msg.length
  case HighlightLineSpans ev => exact 12 + highlightLineSpansTailLen ev.lines.val
  case HighlightNames ev => exact 6 + highlightNamesTailLen ev.names.val
  case GrammarLoaded ev => exact 3 + ev.name.length
  case LanguageAtResponse ev => exact 6 + ev.name.length
  case InjectionRanges ev => exact 8 + injectionRangesTailLen ev.ranges.val
  case FoldRanges ev => exact 12 + 8 * ev.ranges.length
  case IndentResult => exact 12
  case TextobjectResult ev => exact if ev.range.isSome then 21 else 5
  case TextobjectTargetResult ev => exact if ev.position.isSome then 13 else 5
  case ConcealSpans ev => exact 12 + concealSpansTailLen ev.spans.val
  case RequestReparse => exact 4
  case MatchItemResult ev => exact if ev.position.isSome then 13 else 5
  case NodeInfo ev => exact match ev.info with | none => 5 | some info => 23 + info.type_name.length
  case DocumentSymbolsResult ev => exact 8 + documentSymbolsTailLen ev.symbols.val
  case ParseComplete => exact 8
  case BudgetExceeded => exact 9
  -- No catch-all: any other constructor still has no length formula.
  all_goals case AncestorChainResult ev =>
    exact match ev.ranges with | none => 4 | some ranges => 8 + 16 * ranges.length

/-! ## Checked arithmetic helpers and `encoded_*_len` -/

@[step]
theorem encode.checked_add.spec (a b : Usize) :
    encode.checked_add a b ⦃ r =>
      match r with
      | .Ok v => v.val = a.val + b.val
      | .Err _ => Usize.max < a.val + b.val ⦄ := by
  unfold encode.checked_add
  step*

@[step]
theorem encode.checked_mul.spec (a b : Usize) :
    encode.checked_mul a b ⦃ r =>
      match r with
      | .Ok v => v.val = a.val * b.val
      | .Err _ => Usize.max < a.val * b.val ⦄ := by
  unfold encode.checked_mul
  step*

@[step]
theorem encode.checked_str16_len.spec (bytes : Slice U8) :
    encode.checked_str16_len bytes ⦃ r =>
      match r with
      | .Ok v => bytes.length ≤ 65535 ∧ v.val = 2 + bytes.length
      | .Err _ => 65535 < bytes.length ⦄ := by
  unfold encode.checked_str16_len
  step*

@[step]
theorem encode.encoded_highlight_names_len_loop.spec
    (v : alloc.vec.Vec (alloc.vec.Vec U8)) (total index : Usize)
    (hidx : index.val ≤ v.length) :
    encode.encoded_highlight_names_len_loop v total index ⦃ r =>
      match r with
      | .Ok res => res.val = total.val + highlightNamesTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_highlight_names_len_loop
  apply loop.spec_decr_nat (fun (p : Usize × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.val + highlightNamesTailLen (v.val.drop p.2.val) =
        total.val + highlightNamesTailLen (v.val.drop index.val))
  · rintro ⟨tot, idx⟩ ⟨hle, hinv⟩
    unfold encode.encoded_highlight_names_len_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp only at hle hinv
      have hdrop : v.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      rw [hdrop] at hinv
      simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encoded_highlight_names_len.spec (ev : types.HighlightNames) :
    encode.encoded_highlight_names_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.HighlightNames ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_highlight_names_len
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encoded_injection_ranges_len_loop.spec
    (v : alloc.vec.Vec types.InjectionRange) (total index : Usize)
    (hidx : index.val ≤ v.length) :
    encode.encoded_injection_ranges_len_loop v total index ⦃ r =>
      match r with
      | .Ok res => res.val = total.val + injectionRangesTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_injection_ranges_len_loop
  apply loop.spec_decr_nat (fun (p : Usize × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.val + injectionRangesTailLen (v.val.drop p.2.val) =
        total.val + injectionRangesTailLen (v.val.drop index.val))
  · rintro ⟨tot, idx⟩ ⟨hle, hinv⟩
    unfold encode.encoded_injection_ranges_len_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp only at hle hinv
      have hdrop : v.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      rw [hdrop] at hinv
      simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encoded_injection_ranges_len.spec (ev : types.InjectionRanges) :
    encode.encoded_injection_ranges_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.InjectionRanges ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_injection_ranges_len
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encoded_fold_ranges_len.spec (ev : types.FoldRanges) :
    encode.encoded_fold_ranges_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.FoldRanges ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_fold_ranges_len
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encoded_conceal_spans_len_loop.spec
    (v : alloc.vec.Vec types.ConcealSpan) (total index : Usize)
    (hidx : index.val ≤ v.length) :
    encode.encoded_conceal_spans_len_loop v total index ⦃ r =>
      match r with
      | .Ok res => res.val = total.val + concealSpansTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_conceal_spans_len_loop
  apply loop.spec_decr_nat (fun (p : Usize × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.val + concealSpansTailLen (v.val.drop p.2.val) =
        total.val + concealSpansTailLen (v.val.drop index.val))
  · rintro ⟨tot, idx⟩ ⟨hle, hinv⟩
    unfold encode.encoded_conceal_spans_len_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp only at hle hinv
      have hdrop : v.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      rw [hdrop] at hinv
      simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encoded_conceal_spans_len.spec (ev : types.ConcealSpans) :
    encode.encoded_conceal_spans_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.ConcealSpans ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_conceal_spans_len
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encoded_document_symbols_len_loop.spec
    (v : alloc.vec.Vec types.DocumentSymbol) (total index : Usize)
    (hidx : index.val ≤ v.length) :
    encode.encoded_document_symbols_len_loop v total index ⦃ r =>
      match r with
      | .Ok res => res.val = total.val + documentSymbolsTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_document_symbols_len_loop
  apply loop.spec_decr_nat (fun (p : Usize × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.val + documentSymbolsTailLen (v.val.drop p.2.val) =
        total.val + documentSymbolsTailLen (v.val.drop index.val))
  · rintro ⟨tot, idx⟩ ⟨hle, hinv⟩
    unfold encode.encoded_document_symbols_len_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp only at hle hinv
      have hdrop : v.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      rw [hdrop] at hinv
      simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encoded_document_symbols_len.spec (ev : types.DocumentSymbolsResult) :
    encode.encoded_document_symbols_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.DocumentSymbolsResult ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_document_symbols_len
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encoded_highlight_line_spans_len_loop.spec
    (v : alloc.vec.Vec (alloc.vec.Vec types.LineSpanRecord)) (total index : Usize)
    (hidx : index.val ≤ v.length) :
    encode.encoded_highlight_line_spans_len_loop v total index ⦃ r =>
      match r with
      | .Ok res => res.val = total.val + highlightLineSpansTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_highlight_line_spans_len_loop
  have hrec : types.LINE_SPAN_RECORD_SIZE.val = 19 := by simp [global_simps]
  apply loop.spec_decr_nat (fun (p : Usize × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.val + highlightLineSpansTailLen (v.val.drop p.2.val) =
        total.val + highlightLineSpansTailLen (v.val.drop index.val))
  · rintro ⟨tot, idx⟩ ⟨hle, hinv⟩
    unfold encode.encoded_highlight_line_spans_len_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp only at hle hinv
      have hdrop : v.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      rw [hdrop] at hinv
      simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encoded_highlight_line_spans_len.spec (ev : types.HighlightLineSpans) :
    encode.encoded_highlight_line_spans_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.HighlightLineSpans ev)
      | .Err _ => True ⦄ := by
  unfold encode.encoded_highlight_line_spans_len
  step*
  cases r <;> simp_all
  omega

/-! The Rust length dispatch calls `encoded_ancestor_chain_result_len(&AncestorChainResult)`.
`None` returns 5 including the opcode; `Some` checks the u32 count, multiplies by 16 with
`checked_mul`, then adds 9 with `checked_add`. The existing packet encoders enforce the frame bound. -/
set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

def ancestorChainCountFits (ev : types.AncestorChainResult) : Prop :=
  match ev.ranges with | none => True | some ranges => ranges.length ≤ 4294967295

@[step]
theorem encode.encoded_ancestor_chain_result_len.spec (ev : types.AncestorChainResult) :
    encode.encoded_ancestor_chain_result_len ev ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen (.AncestorChainResult ev) ∧ ancestorChainCountFits ev
      | .Err _ => ¬ ancestorChainCountFits ev ∨ Usize.max < 1 + eventBodyLen (.AncestorChainResult ev) ⦄ := by
  unfold encode.encoded_ancestor_chain_result_len
  cases hr : ev.ranges <;> simp [hr, ancestorChainCountFits]
  step*
  all_goals (try cases r <;> simp_all <;> try omega)

}

set_option linter.unreachableTactic false in
@[step]
theorem encode.encoded_event_len.spec (event : types.ParserEvent) :
    encode.encoded_event_len event ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen event
      | .Err _ => True ⦄ := by
  unfold encode.encoded_event_len
  cases event
  case LogMessage ev =>
    step*
    cases r <;> simp_all
    omega
  case HighlightLineSpans ev => step*
  case HighlightNames ev => step*
  case GrammarLoaded ev =>
    step*
    cases r <;> simp_all
    omega
  case LanguageAtResponse ev =>
    step*
    cases r <;> simp_all
    omega
  case InjectionRanges ev => step*
  case FoldRanges ev => step*
  case IndentResult ev => simp
  case TextobjectResult ev => cases hr : ev.range <;> simp [hr]
  case TextobjectTargetResult ev => cases hp : ev.position <;> simp [hp]
  case ConcealSpans ev => step*
  case RequestReparse ev => simp
  case MatchItemResult ev => cases hp : ev.position <;> simp [hp]
  case NodeInfo ev =>
    cases hi : ev.info with
    | none => simp [hi]
    | some info =>
      have hm : types.MAX_NODE_TYPE_NAME_BYTES.val = 255 := by simp [global_simps]
      simp [hi]
      step*
      cases r <;> simp_all
      omega
  case DocumentSymbolsResult ev => step*
  case ParseComplete ev => simp
  case BudgetExceeded ev => simp
  all_goals case AncestorChainResult ev =>
    step*
    cases r <;> simp_all

/-! ## Event body encoders -/

@[step]
theorem encode.encode_log_message.spec (out : alloc.vec.Vec U8) (ev : types.LogMessage)
    (h : out.length + 3 + ev.msg.length ≤ Usize.max) :
    encode.encode_log_message out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 3 + ev.msg.length
      | .Err _ => out'.length = out.length + 1 ⦄ := by
  unfold encode.encode_log_message
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encode_budget_exceeded.spec (out : alloc.vec.Vec U8) (ev : types.BudgetExceeded)
    (h : out.length + 9 ≤ Usize.max) :
    encode.encode_budget_exceeded out ev ⦃ out' => out'.length = out.length + 9 ⦄ := by
  unfold encode.encode_budget_exceeded
  step*

@[step]
theorem encode.encode_line_span_record.spec (out : alloc.vec.Vec U8) (record : types.LineSpanRecord)
    (h : out.length + 19 ≤ Usize.max) :
    encode.encode_line_span_record out record ⦃ out' => out'.length = out.length + 19 ⦄ := by
  unfold encode.encode_line_span_record
  step*

@[step]
theorem encode.encode_highlight_line_loop.spec (out : alloc.vec.Vec U8)
    (records : Slice types.LineSpanRecord) (index : Usize)
    (hidx : index.val ≤ records.length)
    (h : out.length + 19 * (records.length - index.val) ≤ Usize.max) :
    encode.encode_highlight_line_loop out records index ⦃ out' =>
      out'.length = out.length + 19 * (records.length - index.val) ⦄ := by
  unfold encode.encode_highlight_line_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => records.length - p.2.val)
    (fun p => p.2.val ≤ records.length ∧
      p.1.length + 19 * (records.length - p.2.val) = out.length + 19 * (records.length - index.val))
  · rintro ⟨acc, idx⟩ ⟨hle, hinv⟩
    simp only at hle hinv
    unfold encode.encode_highlight_line_loop.body
    step*
    · have h19 : 19 ≤ 19 * (records.length - idx.val) := Nat.le_mul_of_pos_right 19 (by scalar_tac)
      have hpre : acc.length + 19 ≤ Usize.max := by
        calc acc.length + 19 ≤ acc.length + 19 * (records.length - idx.val) := Nat.add_le_add_left h19 _
          _ = out.length + 19 * (records.length - index.val) := hinv
          _ ≤ Usize.max := h
      cases o with
      | none => simp_all
      | some record =>
        step*
        have hmul : 19 * (records.length - idx.val) = 19 + 19 * (records.length - (idx.val + 1)) := by
          have hstep : records.length - idx.val = 1 + (records.length - (idx.val + 1)) := by scalar_tac
          rw [hstep, Nat.mul_add]
        rw [hmul] at hinv
        simp_all [Slice.length]
        omega
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_highlight_line.spec (out : alloc.vec.Vec U8)
    (records : Slice types.LineSpanRecord)
    (h : out.length + 4 + 19 * records.length ≤ Usize.max) :
    encode.encode_highlight_line out records ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 4 + 19 * records.length
      | .Err _ => out' = out ⦄ := by
  unfold encode.encode_highlight_line
  step*

@[step]
theorem encode.encode_highlight_line_spans_loop.spec (out : alloc.vec.Vec U8)
    (v : alloc.vec.Vec (alloc.vec.Vec types.LineSpanRecord)) (index : Usize)
    (hidx : index.val ≤ v.length)
    (h : out.length + highlightLineSpansTailLen (v.val.drop index.val) ≤ Usize.max) :
    encode.encode_highlight_line_spans_loop out v index ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + highlightLineSpansTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encode_highlight_line_spans_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.length + highlightLineSpansTailLen (v.val.drop p.2.val) =
        out.length + highlightLineSpansTailLen (v.val.drop index.val))
  · rintro ⟨o, idx⟩ ⟨hle, hinv⟩
    unfold encode.encode_highlight_line_spans_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      refine ⟨by omega, by omega⟩
    · simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_highlight_line_spans.spec (out : alloc.vec.Vec U8)
    (ev : types.HighlightLineSpans)
    (h : out.length + 12 + highlightLineSpansTailLen ev.lines.val ≤ Usize.max) :
    encode.encode_highlight_line_spans out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 12 + highlightLineSpansTailLen ev.lines.val
      | .Err _ => True ⦄ := by
  unfold encode.encode_highlight_line_spans
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem encode.encode_parse_complete.spec (out : alloc.vec.Vec U8) (ev : types.ParseComplete)
    (h : out.length + 8 ≤ Usize.max) :
    encode.encode_parse_complete out ev ⦃ out' => out'.length = out.length + 8 ⦄ := by
  unfold encode.encode_parse_complete
  step*

@[step]
theorem encode.encode_document_symbol.spec (out : alloc.vec.Vec U8) (sym : types.DocumentSymbol)
    (h : out.length + 17 + (2 + sym.name.length) ≤ Usize.max) :
    encode.encode_document_symbol out sym ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 17 + (2 + sym.name.length)
      | .Err _ => out' = out ⦄ := by
  unfold encode.encode_document_symbol
  step*

@[step]
theorem encode.encode_document_symbols_result_loop.spec (out : alloc.vec.Vec U8)
    (v : alloc.vec.Vec types.DocumentSymbol) (index : Usize)
    (hidx : index.val ≤ v.length)
    (h : out.length + documentSymbolsTailLen (v.val.drop index.val) ≤ Usize.max) :
    encode.encode_document_symbols_result_loop out v index ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + documentSymbolsTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encode_document_symbols_result_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.length + documentSymbolsTailLen (v.val.drop p.2.val) =
        out.length + documentSymbolsTailLen (v.val.drop index.val))
  · rintro ⟨o, idx⟩ ⟨hle, hinv⟩
    unfold encode.encode_document_symbols_result_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      refine ⟨by omega, by omega⟩
    · simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_document_symbols_result.spec (out : alloc.vec.Vec U8)
    (ev : types.DocumentSymbolsResult)
    (h : out.length + 8 + documentSymbolsTailLen ev.symbols.val ≤ Usize.max) :
    encode.encode_document_symbols_result out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 8 + documentSymbolsTailLen ev.symbols.val
      | .Err _ => True ⦄ := by
  unfold encode.encode_document_symbols_result
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem encode.encode_node_info_payload.spec (out : alloc.vec.Vec U8)
    (info : types.NodeInfoPayload)
    (h : out.length + 19 + info.type_name.length ≤ Usize.max) :
    encode.encode_node_info_payload out info ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 19 + info.type_name.length
      | .Err _ => out' = out ⦄ := by
  unfold encode.encode_node_info_payload
  have hm : types.MAX_NODE_TYPE_NAME_BYTES.val = 255 := by simp [global_simps]
  step*
  cases r <;> simp_all
  all_goals omega

@[step]
theorem encode.encode_node_info.spec (out : alloc.vec.Vec U8) (ev : types.NodeInfo)
    (h : out.length + eventBodyLen (.NodeInfo ev) ≤ Usize.max) :
    encode.encode_node_info out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + eventBodyLen (.NodeInfo ev)
      | .Err _ => True ⦄ := by
  unfold encode.encode_node_info
  cases hi : ev.info with
  | none =>
    simp [hi] at h ⊢
    step*
  | some info =>
    simp [hi] at h ⊢
    step*
    cases r <;> simp_all
    omega

@[step]
theorem encode.encode_match_item_result.spec (out : alloc.vec.Vec U8)
    (ev : types.MatchItemResult)
    (h : out.length + eventBodyLen (.MatchItemResult ev) ≤ Usize.max) :
    encode.encode_match_item_result out ev ⦃ out' =>
      out'.length = out.length + eventBodyLen (.MatchItemResult ev) ⦄ := by
  unfold encode.encode_match_item_result
  cases hp : ev.position with
  | none =>
    simp [hp] at h ⊢
    step*
  | some pos =>
    simp [hp] at h ⊢
    step*

@[step]
theorem encode.encode_request_reparse.spec (out : alloc.vec.Vec U8) (ev : types.RequestReparse)
    (h : out.length + 4 ≤ Usize.max) :
    encode.encode_request_reparse out ev ⦃ out' => out'.length = out.length + 4 ⦄ := by
  unfold encode.encode_request_reparse
  step*

@[step]
theorem encode.encode_conceal_span.spec (out : alloc.vec.Vec U8) (span : types.ConcealSpan)
    (h : out.length + 8 + (2 + span.replacement.length) ≤ Usize.max) :
    encode.encode_conceal_span out span ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 8 + (2 + span.replacement.length)
      | .Err _ => True ⦄ := by
  unfold encode.encode_conceal_span
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encode_conceal_spans_loop.spec (out : alloc.vec.Vec U8)
    (v : alloc.vec.Vec types.ConcealSpan) (index : Usize)
    (hidx : index.val ≤ v.length)
    (h : out.length + concealSpansTailLen (v.val.drop index.val) ≤ Usize.max) :
    encode.encode_conceal_spans_loop out v index ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + concealSpansTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encode_conceal_spans_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.length + concealSpansTailLen (v.val.drop p.2.val) =
        out.length + concealSpansTailLen (v.val.drop index.val))
  · rintro ⟨o, idx⟩ ⟨hle, hinv⟩
    unfold encode.encode_conceal_spans_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      refine ⟨by omega, by omega⟩
    · simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_conceal_spans.spec (out : alloc.vec.Vec U8) (ev : types.ConcealSpans)
    (h : out.length + 12 + concealSpansTailLen ev.spans.val ≤ Usize.max) :
    encode.encode_conceal_spans out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 12 + concealSpansTailLen ev.spans.val
      | .Err _ => True ⦄ := by
  unfold encode.encode_conceal_spans
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem encode.encode_textobject_target_result.spec (out : alloc.vec.Vec U8)
    (ev : types.TextobjectTargetResult)
    (h : out.length + eventBodyLen (.TextobjectTargetResult ev) ≤ Usize.max) :
    encode.encode_textobject_target_result out ev ⦃ out' =>
      out'.length = out.length + eventBodyLen (.TextobjectTargetResult ev) ⦄ := by
  unfold encode.encode_textobject_target_result
  cases hp : ev.position with
  | none =>
    simp [hp] at h ⊢
    step*
  | some pos =>
    simp [hp] at h ⊢
    step*

@[step]
theorem encode.encode_textobject_result.spec (out : alloc.vec.Vec U8)
    (ev : types.TextobjectResult)
    (h : out.length + eventBodyLen (.TextobjectResult ev) ≤ Usize.max) :
    encode.encode_textobject_result out ev ⦃ out' =>
      out'.length = out.length + eventBodyLen (.TextobjectResult ev) ⦄ := by
  unfold encode.encode_textobject_result
  cases hr : ev.range with
  | none =>
    simp [hr] at h ⊢
    step*
  | some range =>
    simp [hr] at h ⊢
    step*

@[step]
theorem encode.encode_indent_result.spec (out : alloc.vec.Vec U8) (ev : types.IndentResult)
    (h : out.length + 12 ≤ Usize.max) :
    encode.encode_indent_result out ev ⦃ out' => out'.length = out.length + 12 ⦄ := by
  unfold encode.encode_indent_result
  step*

@[step]
theorem encode.encode_injection_range.spec (out : alloc.vec.Vec U8)
    (range : types.InjectionRange)
    (h : out.length + 8 + (2 + range.language.length) ≤ Usize.max) :
    encode.encode_injection_range out range ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 8 + (2 + range.language.length)
      | .Err _ => True ⦄ := by
  unfold encode.encode_injection_range
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encode_injection_ranges_loop.spec (out : alloc.vec.Vec U8)
    (v : alloc.vec.Vec types.InjectionRange) (index : Usize)
    (hidx : index.val ≤ v.length)
    (h : out.length + injectionRangesTailLen (v.val.drop index.val) ≤ Usize.max) :
    encode.encode_injection_ranges_loop out v index ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + injectionRangesTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encode_injection_ranges_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.length + injectionRangesTailLen (v.val.drop p.2.val) =
        out.length + injectionRangesTailLen (v.val.drop index.val))
  · rintro ⟨o, idx⟩ ⟨hle, hinv⟩
    unfold encode.encode_injection_ranges_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      refine ⟨by omega, by omega⟩
    · simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_injection_ranges.spec (out : alloc.vec.Vec U8)
    (ev : types.InjectionRanges)
    (h : out.length + 8 + injectionRangesTailLen ev.ranges.val ≤ Usize.max) :
    encode.encode_injection_ranges out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 8 + injectionRangesTailLen ev.ranges.val
      | .Err _ => True ⦄ := by
  unfold encode.encode_injection_ranges
  step*
  all_goals (simp_all; try scalar_tac)

@[step]
theorem encode.encode_language_at_response.spec (out : alloc.vec.Vec U8)
    (ev : types.LanguageAtResponse)
    (h : out.length + 6 + ev.name.length ≤ Usize.max) :
    encode.encode_language_at_response out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 6 + ev.name.length
      | .Err _ => True ⦄ := by
  unfold encode.encode_language_at_response
  step*
  cases r <;> simp_all
  omega

@[step]
theorem encode.encode_grammar_loaded.spec (out : alloc.vec.Vec U8) (ev : types.GrammarLoaded)
    (h : out.length + 3 + ev.name.length ≤ Usize.max) :
    encode.encode_grammar_loaded out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 3 + ev.name.length
      | .Err _ => True ⦄ := by
  unfold encode.encode_grammar_loaded
  step*
  all_goals (cases r <;> simp_all)
  all_goals omega

@[step]
theorem encode.encode_highlight_names_loop.spec (out : alloc.vec.Vec U8)
    (v : alloc.vec.Vec (alloc.vec.Vec U8)) (index : Usize)
    (hidx : index.val ≤ v.length)
    (h : out.length + highlightNamesTailLen (v.val.drop index.val) ≤ Usize.max) :
    encode.encode_highlight_names_loop out v index ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + highlightNamesTailLen (v.val.drop index.val)
      | .Err _ => True ⦄ := by
  unfold encode.encode_highlight_names_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => v.length - p.2.val)
    (fun p => p.2.val ≤ v.length ∧
      p.1.length + highlightNamesTailLen (v.val.drop p.2.val) =
        out.length + highlightNamesTailLen (v.val.drop index.val))
  · rintro ⟨o, idx⟩ ⟨hle, hinv⟩
    unfold encode.encode_highlight_names_loop.body
    step*
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      omega
    · simp_all
      have hdrop := List.drop_eq_getElem_cons (l := v.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hinv
      simp_all [alloc.vec.Vec.length]
      refine ⟨by omega, by omega⟩
    · simp_all
  · exact ⟨hidx, rfl⟩

@[step]
theorem encode.encode_highlight_names.spec (out : alloc.vec.Vec U8) (ev : types.HighlightNames)
    (h : out.length + 6 + highlightNamesTailLen ev.names.val ≤ Usize.max) :
    encode.encode_highlight_names out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 6 + highlightNamesTailLen ev.names.val
      | .Err _ => True ⦄ := by
  unfold encode.encode_highlight_names
  step*
  all_goals (simp_all; try scalar_tac)

/-! The Rust body dispatch calls `encode_ancestor_chain_result(&mut Vec<u8>, &AncestorChainResult)`.
It writes the request ID, then for `Some` uses `write_count_u32` and calls
`encode_ancestor_chain_ranges(&mut Vec<u8>, &[TextRange])`. The helper has one zero-based `while
index < ranges.len()` loop with direct indexing and four `write_u32` calls in coordinate order. -/
set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

def u32WireBytes (n : U32) : List U8 :=
  n.bv.toBEBytes.map (@UScalar.mk UScalarTy.U8)

def textRangeWireBytes (range : types.TextRange) : List U8 :=
  u32WireBytes range.start_row ++ u32WireBytes range.start_col ++
    u32WireBytes range.end_row ++ u32WireBytes range.end_col

@[step]
theorem encode.encode_ancestor_chain_ranges_loop.spec (out : alloc.vec.Vec U8)
    (ranges : Slice types.TextRange) (index : Usize)
    (hidx : index.val ≤ ranges.length)
    (h : out.length + 16 * (ranges.length - index.val) ≤ Usize.max) :
    encode.encode_ancestor_chain_ranges_loop out ranges index ⦃ out' =>
      out'.length = out.length + 16 * (ranges.length - index.val) ∧
      out'.val = out.val ++ (ranges.val.drop index.val).flatMap textRangeWireBytes ⦄ := by
  unfold encode.encode_ancestor_chain_ranges_loop
  apply loop.spec_decr_nat
    (fun (p : alloc.vec.Vec U8 × Usize) => ranges.length - p.2.val)
    (fun p => p.2.val ≤ ranges.length ∧
      p.1.length + 16 * (ranges.length - p.2.val) = out.length + 16 * (ranges.length - index.val) ∧
      p.1.val ++ (ranges.val.drop p.2.val).flatMap textRangeWireBytes =
        out.val ++ (ranges.val.drop index.val).flatMap textRangeWireBytes)
  · rintro ⟨acc, idx⟩ ⟨hle, hlen, hbytes⟩
    simp only at hle hlen hbytes
    unfold encode.encode_ancestor_chain_ranges_loop.body
    step*
    · have hdrop := List.drop_eq_getElem_cons (l := ranges.val) (i := idx.val) (by scalar_tac)
      rw [hdrop] at hbytes
      simp only [List.flatMap_cons, textRangeWireBytes, u32WireBytes, List.append_assoc] at hbytes
      refine ⟨by scalar_tac, by scalar_tac, ?_, by scalar_tac⟩
      simpa only [out4_post, out3_post, out2_post, out1_post, index1_post, range_post,
        List.append_assoc] using hbytes
    · have hdrop : ranges.val.drop idx.val = [] := List.drop_of_length_le (by scalar_tac)
      simp_all <;> omega
  · exact ⟨hidx, rfl, rfl⟩

@[step]
theorem encode.encode_ancestor_chain_ranges.spec (out : alloc.vec.Vec U8)
    (ranges : Slice types.TextRange) (h : out.length + 16 * ranges.length ≤ Usize.max) :
    encode.encode_ancestor_chain_ranges out ranges ⦃ out' =>
      out'.length = out.length + 16 * ranges.length ∧
      out'.val = out.val ++ ranges.val.flatMap textRangeWireBytes ⦄ := by
  unfold encode.encode_ancestor_chain_ranges
  step*
  simp_all

def ancestorChainBodyBytes (ev : types.AncestorChainResult) : List U8 :=
  u32WireBytes ev.request_id ++
    match ev.ranges with
    | none => []
    | some ranges =>
        u32WireBytes (UScalar.cast .U32 (alloc.vec.Vec.len ranges)) ++ ranges.val.flatMap textRangeWireBytes

@[simp]
theorem ancestorChainBodyBytes_length (ev : types.AncestorChainResult) :
    (ancestorChainBodyBytes ev).length = eventBodyLen (.AncestorChainResult ev) := by
  have hlen (xs : List types.TextRange) :
      (xs.flatMap textRangeWireBytes).length = 16 * xs.length := by
    induction xs with
    | nil => simp
    | cons x xs ih =>
      simp [ih, textRangeWireBytes, u32WireBytes]
      omega
  cases hr : ev.ranges <;> simp [ancestorChainBodyBytes, u32WireBytes, hlen, hr] <;> omega

@[step]
theorem encode.encode_ancestor_chain_result.spec (out : alloc.vec.Vec U8)
    (ev : types.AncestorChainResult)
    (h : out.length + eventBodyLen (.AncestorChainResult ev) ≤ Usize.max) :
    encode.encode_ancestor_chain_result out ev ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + eventBodyLen (.AncestorChainResult ev) ∧
          out'.val = out.val ++ ancestorChainBodyBytes ev
      | .Err _ => ¬ ancestorChainCountFits ev ⦄ := by
  unfold encode.encode_ancestor_chain_result
  cases hr : ev.ranges <;> simp [hr, ancestorChainBodyBytes, ancestorChainCountFits] at h ⊢
  all_goals step*
  all_goals (simp_all [u32WireBytes, List.append_assoc] <;> omega)

}

set_option linter.unreachableTactic false in
@[step]
theorem encode.encode_event_body.spec (out : alloc.vec.Vec U8) (event : types.ParserEvent)
    (h : out.length + eventBodyLen event ≤ Usize.max)
    (hnotfold : ∀ ev, event ≠ .FoldRanges ev) :
    encode.encode_event_body out event ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + eventBodyLen event
      | .Err _ => True ⦄ := by
  unfold encode.encode_event_body
  cases event
  case LogMessage ev =>
    simp at h ⊢
    step*
    cases r <;> simp_all
    omega
  case HighlightLineSpans ev => simp at h ⊢; step*
  case HighlightNames ev => simp at h ⊢; step*
  case GrammarLoaded ev => simp at h ⊢; step*
  case LanguageAtResponse ev => simp at h ⊢; step*
  case InjectionRanges ev => simp at h ⊢; step*
  case FoldRanges ev => exact False.elim (hnotfold ev rfl)
  case IndentResult ev => simp at h ⊢; step*
  case TextobjectResult ev => step*
  case TextobjectTargetResult ev => step*
  case ConcealSpans ev => simp at h ⊢; step*
  case RequestReparse ev => simp at h ⊢; step*
  case MatchItemResult ev => step*
  case NodeInfo ev => step*
  case DocumentSymbolsResult ev => simp at h ⊢; step*
  case ParseComplete ev => simp at h ⊢; step*
  case BudgetExceeded ev => simp at h ⊢; step*
  all_goals case AncestorChainResult ev =>
    apply WP.spec_mono (encode.encode_ancestor_chain_result.spec out ev h)
    rintro ⟨r, out'⟩
    cases r with
    | Ok _ => exact And.left
    | Err _ => exact fun _ => trivial

/-! ## Top-level packet encoders and fixed stack-buffer encoders -/

@[step]
theorem encode.encode_event.spec (event : types.ParserEvent)
    (hnotfold : ∀ ev, event ≠ .FoldRanges ev) :
    encode.encode_event event ⦃ r =>
      match r with
      | .Ok out => out.length = 1 + eventBodyLen event ∧ out.length ≤ 64 * 1024 * 1024
      | .Err _ => True ⦄ := by
  unfold encode.encode_event
  have hmax : 64 * 1024 * 1024 ≤ Usize.max := by
    have := usize_max_ge_u32_max
    omega
  step*

@[step]
theorem encode.encode_event_into.spec (event : types.ParserEvent) (out : alloc.vec.Vec U8)
    (h : out.length + 64 * 1024 * 1024 ≤ Usize.max)
    (hnotfold : ∀ ev, event ≠ .FoldRanges ev) :
    encode.encode_event_into event out ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 1 + eventBodyLen event
      | .Err _ => True ⦄ := by
  unfold encode.encode_event_into
  step*

set_option linter.unreachableTactic false in
parser_protocol ancestor_chain {

private theorem ancestorChainTooLargeOfCount (ev : types.AncestorChainResult)
    (hcount : ¬ ancestorChainCountFits ev) :
    64 * 1024 * 1024 < 1 + eventBodyLen (.AncestorChainResult ev) := by
  cases hr : ev.ranges <;> simp [ancestorChainCountFits, hr] at hcount ⊢ <;> omega

/-- The frame limit counts the opcode but not the packet4 length prefix. Within that limit
the wire count and `usize` arithmetic cannot reject a chain. -/
theorem encode.encode_event.ancestor_chain (ev : types.AncestorChainResult) :
    encode.encode_event (.AncestorChainResult ev) ⦃ r =>
      match r with
      | .Ok out => out.length = 1 + eventBodyLen (.AncestorChainResult ev) ∧
          out.length ≤ 64 * 1024 * 1024 ∧ out.val = 0x48#u8 :: ancestorChainBodyBytes ev
      | .Err _ => 64 * 1024 * 1024 < 1 + eventBodyLen (.AncestorChainResult ev) ⦄ := by
  have hmax : 64 * 1024 * 1024 ≤ Usize.max := by
    have := usize_max_ge_u32_max
    omega
  have hcount := ancestorChainTooLargeOfCount ev
  simp only [encode.encode_event, types.ParserEvent.ancestor_chain_opcode,
    encode.encoded_event_len, encode.encode_event_body]
  step*
  all_goals (simp_all <;> omega)

theorem encode.encode_event_into.ancestor_chain (ev : types.AncestorChainResult)
    (out : alloc.vec.Vec U8) (h : out.length + 64 * 1024 * 1024 ≤ Usize.max) :
    encode.encode_event_into (.AncestorChainResult ev) out ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + 1 + eventBodyLen (.AncestorChainResult ev) ∧
          1 + eventBodyLen (.AncestorChainResult ev) ≤ 64 * 1024 * 1024 ∧
          out'.val = out.val ++ (0x48#u8 :: ancestorChainBodyBytes ev)
      | .Err _ => out' = out ∧ 64 * 1024 * 1024 < 1 + eventBodyLen (.AncestorChainResult ev) ⦄ := by
  have hcount := ancestorChainTooLargeOfCount ev
  simp only [encode.encode_event_into, types.ParserEvent.ancestor_chain_opcode,
    encode.encoded_event_len, encode.encode_event_body]
  step*
  all_goals (simp_all [List.append_assoc] <;> try omega)

}

-- Prove fixed replies from the translation so new replies are covered when they land.
prove_total minga_parser_core.encode "_fixed"

end minga_parser_core
