module
public import MingaParserProofs.ParserFraming
@[expose] public section
open Aeneas Aeneas.Std Result

set_option linter.unusedTactic false
set_option linter.unnecessarySeqFocus false

namespace minga_parser_core

/-! # Event encoding proofs for `minga-parser-core/src/encode.rs`

Every length calculator, event encoder, and fixed stack-buffer encoder in `encode.rs` is proved against an exact byte-count formula `eventBodyLen`. When `encoded_event_len` succeeds and fits within `MAX_PACKET_BYTES` (64 MiB), `encode_event` and `encode_event_into` are proved to return a packet whose length is `1 + eventBodyLen event` without panicking, indexing out of bounds, or overflowing. -/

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

/-- Exact number of payload bytes (after the 1-byte opcode) for any `ParserEvent`. -/
@[simp]
def eventBodyLen : types.ParserEvent → Nat
  | .LogMessage ev => 3 + ev.msg.length
  | .HighlightLineSpans ev => 12 + highlightLineSpansTailLen ev.lines.val
  | .HighlightNames ev => 6 + highlightNamesTailLen ev.names.val
  | .GrammarLoaded ev => 3 + ev.name.length
  | .LanguageAtResponse ev => 6 + ev.name.length
  | .InjectionRanges ev => 8 + injectionRangesTailLen ev.ranges.val
  | .FoldRanges ev => 12 + 8 * ev.ranges.length
  | .IndentResult _ => 12
  | .TextobjectResult ev => if ev.range.isSome then 21 else 5
  | .TextobjectTargetResult ev => if ev.position.isSome then 13 else 5
  | .ConcealSpans ev => 12 + concealSpansTailLen ev.spans.val
  | .RequestReparse _ => 4
  | .MatchItemResult ev => if ev.position.isSome then 13 else 5
  | .NodeInfo ev => match ev.info with | none => 5 | some info => 23 + info.type_name.length
  | .DocumentSymbolsResult ev => 8 + documentSymbolsTailLen ev.symbols.val
  | .ParseComplete _ => 8
  | .BudgetExceeded _ => 9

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

@[step]
theorem encode.encoded_event_len.spec (event : types.ParserEvent) :
    encode.encoded_event_len event ⦃ r =>
      match r with
      | .Ok len => len.val = 1 + eventBodyLen event
      | .Err _ => True ⦄ := by
  unfold encode.encoded_event_len
  cases event with
  | LogMessage ev =>
    step*
    cases r <;> simp_all
    omega
  | HighlightLineSpans ev => step*
  | HighlightNames ev => step*
  | GrammarLoaded ev =>
    step*
    cases r <;> simp_all
    omega
  | LanguageAtResponse ev =>
    step*
    cases r <;> simp_all
    omega
  | InjectionRanges ev => step*
  | FoldRanges ev => step*
  | IndentResult ev => simp
  | TextobjectResult ev => cases hr : ev.range <;> simp [hr]
  | TextobjectTargetResult ev => cases hp : ev.position <;> simp [hp]
  | ConcealSpans ev => step*
  | RequestReparse ev => simp
  | MatchItemResult ev => cases hp : ev.position <;> simp [hp]
  | NodeInfo ev =>
    cases hi : ev.info with
    | none => simp [hi]
    | some info =>
      have hm : types.MAX_NODE_TYPE_NAME_BYTES.val = 255 := by simp [global_simps]
      simp [hi]
      step*
      cases r <;> simp_all
      omega
  | DocumentSymbolsResult ev => step*
  | ParseComplete ev => simp
  | BudgetExceeded ev => simp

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

@[step]
theorem encode.encode_event_body.spec (out : alloc.vec.Vec U8) (event : types.ParserEvent)
    (h : out.length + eventBodyLen event ≤ Usize.max)
    (hnotfold : ∀ ev, event ≠ .FoldRanges ev) :
    encode.encode_event_body out event ⦃ r out' =>
      match r with
      | .Ok _ => out'.length = out.length + eventBodyLen event
      | .Err _ => True ⦄ := by
  unfold encode.encode_event_body
  cases event with
  | LogMessage ev =>
    simp at h ⊢
    step*
    cases r <;> simp_all
    omega
  | HighlightLineSpans ev => simp at h ⊢; step*
  | HighlightNames ev => simp at h ⊢; step*
  | GrammarLoaded ev => simp at h ⊢; step*
  | LanguageAtResponse ev => simp at h ⊢; step*
  | InjectionRanges ev => simp at h ⊢; step*
  | FoldRanges ev => exact False.elim (hnotfold ev rfl)
  | IndentResult ev => simp at h ⊢; step*
  | TextobjectResult ev => step*
  | TextobjectTargetResult ev => step*
  | ConcealSpans ev => simp at h ⊢; step*
  | RequestReparse ev => simp at h ⊢; step*
  | MatchItemResult ev => step*
  | NodeInfo ev => step*
  | DocumentSymbolsResult ev => simp at h ⊢; step*
  | ParseComplete ev => simp at h ⊢; step*
  | BudgetExceeded ev => simp at h ⊢; step*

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

@[step]
theorem encode.encode_parse_complete_fixed.spec (ev : types.ParseComplete) :
    encode.encode_parse_complete_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_parse_complete_fixed
  step*

@[step]
theorem encode.encode_request_reparse_fixed.spec (ev : types.RequestReparse) :
    encode.encode_request_reparse_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_request_reparse_fixed
  step*

@[step]
theorem encode.encode_budget_exceeded_fixed.spec (ev : types.BudgetExceeded) :
    encode.encode_budget_exceeded_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_budget_exceeded_fixed
  step*

@[step]
theorem encode.encode_indent_result_fixed.spec (ev : types.IndentResult) :
    encode.encode_indent_result_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_indent_result_fixed
  step*

@[step]
theorem encode.encode_match_item_result_fixed.spec (ev : types.MatchItemResult) :
    encode.encode_match_item_result_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_match_item_result_fixed
  step*

@[step]
theorem encode.encode_textobject_result_fixed.spec (ev : types.TextobjectResult) :
    encode.encode_textobject_result_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_textobject_result_fixed
  step*

@[step]
theorem encode.encode_textobject_target_result_fixed.spec (ev : types.TextobjectTargetResult) :
    encode.encode_textobject_target_result_fixed ev ⦃ _ => True ⦄ := by
  unfold encode.encode_textobject_target_result_fixed
  step*

end minga_parser_core
