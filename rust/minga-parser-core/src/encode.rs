//! Binary encoders for all 17 `parser_to_beam` events.
//!
//! Written in the pure, Aeneas-friendly subset: at most one loop per function,
//! loops are the last fallible step, and explicit error propagation via `match`.

use crate::codec::{
    EncodeError, EncodeErrorKind, TooLarge, write_count_u16, write_count_u32, write_i32,
    write_string16, write_u8, write_u16, write_u32,
};
use crate::framing::MAX_PACKET_BYTES;
use crate::types::{
    BudgetExceeded, ConcealSpan, ConcealSpans, DocumentSymbol, DocumentSymbolsResult, FoldRange,
    FoldRanges, GrammarLoaded, HighlightLineSpans, HighlightNames, IndentResult, InjectionRange,
    InjectionRanges, LanguageAtResponse, LineSpanRecord, LogMessage, MAX_NODE_TYPE_NAME_BYTES,
    MatchItemResult, NodeInfo, NodeInfoPayload, ParseComplete, ParserEvent, RequestReparse,
    TextobjectResult, TextobjectTargetResult,
};

/// Encodes one `parser_to_beam` event into its binary wire payload (without `{:packet, 4}` header).
pub fn encode_event(event: &ParserEvent) -> Result<Vec<u8>, EncodeError> {
    let opcode = event.opcode();
    let mut out = Vec::new();
    write_u8(&mut out, opcode);
    match encode_event_body(&mut out, event) {
        Ok(()) => {}
        Err(TooLarge) => {
            return Err(EncodeError {
                opcode,
                offset: out.len(),
                kind: EncodeErrorKind::TooLarge,
            });
        }
    }
    if out.len() > MAX_PACKET_BYTES {
        return Err(EncodeError {
            opcode,
            offset: out.len(),
            kind: EncodeErrorKind::PacketTooLarge,
        });
    }
    Ok(out)
}

fn encode_event_body(out: &mut Vec<u8>, event: &ParserEvent) -> Result<(), TooLarge> {
    match event {
        ParserEvent::HighlightNames(ev) => encode_highlight_names(out, ev),
        ParserEvent::GrammarLoaded(ev) => encode_grammar_loaded(out, ev),
        ParserEvent::LanguageAtResponse(ev) => encode_language_at_response(out, ev),
        ParserEvent::InjectionRanges(ev) => encode_injection_ranges(out, ev),
        ParserEvent::FoldRanges(ev) => encode_fold_ranges(out, ev),
        ParserEvent::IndentResult(ev) => {
            encode_indent_result(out, ev);
            Ok(())
        }
        ParserEvent::TextobjectResult(ev) => {
            encode_textobject_result(out, ev);
            Ok(())
        }
        ParserEvent::TextobjectTargetResult(ev) => {
            encode_textobject_target_result(out, ev);
            Ok(())
        }
        ParserEvent::ConcealSpans(ev) => encode_conceal_spans(out, ev),
        ParserEvent::RequestReparse(ev) => {
            encode_request_reparse(out, ev);
            Ok(())
        }
        ParserEvent::MatchItemResult(ev) => {
            encode_match_item_result(out, ev);
            Ok(())
        }
        ParserEvent::NodeInfo(ev) => encode_node_info(out, ev),
        ParserEvent::DocumentSymbolsResult(ev) => encode_document_symbols_result(out, ev),
        ParserEvent::ParseComplete(ev) => {
            encode_parse_complete(out, ev);
            Ok(())
        }
        ParserEvent::HighlightLineSpans(ev) => encode_highlight_line_spans(out, ev),
        ParserEvent::BudgetExceeded(ev) => {
            encode_budget_exceeded(out, ev);
            Ok(())
        }
        ParserEvent::LogMessage(ev) => encode_log_message(out, ev),
    }
}

fn encode_highlight_names(out: &mut Vec<u8>, ev: &HighlightNames) -> Result<(), TooLarge> {
    write_u32(out, ev.buffer_id);
    match write_count_u16(out, ev.names.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.names.len() {
        if let Some(name) = ev.names.get(index) {
            match write_string16(out, name) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
        }
        index += 1;
    }
    Ok(())
}

fn encode_grammar_loaded(out: &mut Vec<u8>, ev: &GrammarLoaded) -> Result<(), TooLarge> {
    write_u8(out, if ev.success { 1 } else { 0 });
    write_string16(out, &ev.name)
}

fn encode_language_at_response(out: &mut Vec<u8>, ev: &LanguageAtResponse) -> Result<(), TooLarge> {
    write_u32(out, ev.request_id);
    write_string16(out, &ev.name)
}

fn encode_injection_range(out: &mut Vec<u8>, range: &InjectionRange) -> Result<(), TooLarge> {
    write_u32(out, range.start_byte);
    write_u32(out, range.end_byte);
    write_string16(out, &range.language)
}

fn encode_injection_ranges(out: &mut Vec<u8>, ev: &InjectionRanges) -> Result<(), TooLarge> {
    write_u32(out, ev.buffer_id);
    match write_count_u32(out, ev.ranges.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.ranges.len() {
        if let Some(range) = ev.ranges.get(index) {
            match encode_injection_range(out, range) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
        }
        index += 1;
    }
    Ok(())
}

fn encode_fold_range(out: &mut Vec<u8>, range: &FoldRange) {
    write_u32(out, range.start_line);
    write_u32(out, range.end_line);
}

fn encode_fold_ranges(out: &mut Vec<u8>, ev: &FoldRanges) -> Result<(), TooLarge> {
    write_u32(out, ev.buffer_id);
    write_u32(out, ev.version);
    match write_count_u32(out, ev.ranges.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.ranges.len() {
        if let Some(range) = ev.ranges.get(index) {
            encode_fold_range(out, range);
        }
        index += 1;
    }
    Ok(())
}

fn encode_indent_result(out: &mut Vec<u8>, ev: &IndentResult) {
    write_u32(out, ev.request_id);
    write_u32(out, ev.line);
    write_i32(out, ev.indent_level);
}

fn encode_textobject_result(out: &mut Vec<u8>, ev: &TextobjectResult) {
    write_u32(out, ev.request_id);
    match ev.range {
        Some(range) => {
            write_u8(out, 1);
            write_u32(out, range.start_row);
            write_u32(out, range.start_col);
            write_u32(out, range.end_row);
            write_u32(out, range.end_col);
        }
        None => write_u8(out, 0),
    }
}

fn encode_textobject_target_result(out: &mut Vec<u8>, ev: &TextobjectTargetResult) {
    write_u32(out, ev.request_id);
    match ev.position {
        Some(pos) => {
            write_u8(out, 1);
            write_u32(out, pos.row);
            write_u32(out, pos.col);
        }
        None => write_u8(out, 0),
    }
}

fn encode_conceal_span(out: &mut Vec<u8>, span: &ConcealSpan) -> Result<(), TooLarge> {
    write_u32(out, span.start_byte);
    write_u32(out, span.end_byte);
    write_string16(out, &span.replacement)
}

fn encode_conceal_spans(out: &mut Vec<u8>, ev: &ConcealSpans) -> Result<(), TooLarge> {
    write_u32(out, ev.buffer_id);
    write_u32(out, ev.version);
    match write_count_u32(out, ev.spans.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.spans.len() {
        if let Some(span) = ev.spans.get(index) {
            match encode_conceal_span(out, span) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
        }
        index += 1;
    }
    Ok(())
}

fn encode_request_reparse(out: &mut Vec<u8>, ev: &RequestReparse) {
    write_u32(out, ev.buffer_id);
}

fn encode_match_item_result(out: &mut Vec<u8>, ev: &MatchItemResult) {
    write_u32(out, ev.request_id);
    match ev.position {
        Some(pos) => {
            write_u8(out, 1);
            write_u32(out, pos.row);
            write_u32(out, pos.col);
        }
        None => write_u8(out, 0),
    }
}

fn encode_node_info_payload(out: &mut Vec<u8>, info: &NodeInfoPayload) -> Result<(), TooLarge> {
    if info.type_name.len() > MAX_NODE_TYPE_NAME_BYTES {
        return Err(TooLarge);
    }
    write_u8(out, 1);
    write_u32(out, info.start_row);
    write_u32(out, info.start_col);
    write_u32(out, info.end_row);
    write_u32(out, info.end_col);
    write_string16(out, &info.type_name)
}

fn encode_node_info(out: &mut Vec<u8>, ev: &NodeInfo) -> Result<(), TooLarge> {
    write_u32(out, ev.request_id);
    match &ev.info {
        Some(info) => encode_node_info_payload(out, info),
        None => {
            write_u8(out, 0);
            Ok(())
        }
    }
}

fn encode_document_symbol(out: &mut Vec<u8>, sym: &DocumentSymbol) -> Result<(), TooLarge> {
    write_u8(out, sym.kind.to_wire());
    match write_string16(out, &sym.name) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    write_u32(out, sym.start_row);
    write_u32(out, sym.start_col);
    write_u32(out, sym.end_row);
    write_u32(out, sym.end_col);
    Ok(())
}

fn encode_document_symbols_result(
    out: &mut Vec<u8>,
    ev: &DocumentSymbolsResult,
) -> Result<(), TooLarge> {
    write_u32(out, ev.request_id);
    match write_count_u32(out, ev.symbols.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.symbols.len() {
        if let Some(sym) = ev.symbols.get(index) {
            match encode_document_symbol(out, sym) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
        }
        index += 1;
    }
    Ok(())
}

fn encode_parse_complete(out: &mut Vec<u8>, ev: &ParseComplete) {
    write_u32(out, ev.buffer_id);
    write_u32(out, ev.version);
}

fn encode_line_span_record(out: &mut Vec<u8>, record: &LineSpanRecord) {
    write_u32(out, record.start_col);
    write_u32(out, record.end_col);
    write_u32(out, record.width);
    write_u16(out, record.capture_id);
    write_u16(out, record.pattern_index);
    write_u16(out, record.layer);
    write_u8(out, record.flags);
}

fn encode_highlight_line(out: &mut Vec<u8>, records: &[LineSpanRecord]) -> Result<(), TooLarge> {
    match write_count_u32(out, records.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < records.len() {
        if let Some(record) = records.get(index) {
            encode_line_span_record(out, record);
        }
        index += 1;
    }
    Ok(())
}

fn encode_highlight_line_spans(out: &mut Vec<u8>, ev: &HighlightLineSpans) -> Result<(), TooLarge> {
    write_u32(out, ev.buffer_id);
    write_u32(out, ev.version);
    match write_count_u32(out, ev.lines.len()) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let mut index = 0;
    while index < ev.lines.len() {
        if let Some(line) = ev.lines.get(index) {
            match encode_highlight_line(out, line) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
        }
        index += 1;
    }
    Ok(())
}

fn encode_budget_exceeded(out: &mut Vec<u8>, ev: &BudgetExceeded) {
    write_u8(out, ev.subject.to_wire());
    write_u32(out, ev.buffer_id);
    write_u32(out, ev.id);
}

fn encode_log_message(out: &mut Vec<u8>, ev: &LogMessage) -> Result<(), TooLarge> {
    write_u8(out, ev.level.to_wire());
    write_string16(out, &ev.msg)
}
