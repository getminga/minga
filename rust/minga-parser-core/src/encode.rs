//! Binary encoders for all 18 `parser_to_beam` events.
//!
//! Written in the pure, Aeneas-friendly subset: at most one loop per function,
//! loops are the last fallible step, and explicit error propagation via `match`.

use crate::codec::{
    EncodeError, EncodeErrorKind, TooLarge, write_count_u16, write_count_u32, write_i32,
    write_string16, write_u8, write_u32,
};
use crate::framing::MAX_PACKET_BYTES;
use crate::types::{
    AncestorChainResult, BudgetExceeded, ConcealSpan, ConcealSpans, DocumentSymbol,
    DocumentSymbolsResult, FoldRanges, GrammarLoaded, HighlightLineSpans, HighlightNames,
    IndentResult, InjectionRange, InjectionRanges, LINE_SPAN_RECORD_SIZE, LanguageAtResponse,
    LineSpanRecord, LogMessage, MAX_NODE_TYPE_NAME_BYTES, MatchItemResult, NodeInfo,
    NodeInfoPayload, OP_BUDGET_EXCEEDED, OP_INDENT_RESULT, OP_MATCH_ITEM_RESULT, OP_PARSE_COMPLETE,
    OP_REQUEST_REPARSE, OP_TEXTOBJECT_RESULT, OP_TEXTOBJECT_TARGET_RESULT, ParseComplete,
    ParserEvent, RequestReparse, TextRange, TextobjectResult, TextobjectTargetResult,
};

fn checked_add(a: usize, b: usize) -> Result<usize, TooLarge> {
    match a.checked_add(b) {
        Some(v) => Ok(v),
        None => Err(TooLarge),
    }
}

fn checked_mul(a: usize, b: usize) -> Result<usize, TooLarge> {
    match a.checked_mul(b) {
        Some(v) => Ok(v),
        None => Err(TooLarge),
    }
}

fn checked_str16_len(bytes: &[u8]) -> Result<usize, TooLarge> {
    if bytes.len() > 0xFFFF {
        return Err(TooLarge);
    }
    Ok(2 + bytes.len())
}

/// Computes the exact encoded payload length in bytes for `event`, checking all wire field limits.
pub fn encoded_event_len(event: &ParserEvent) -> Result<usize, TooLarge> {
    match event {
        ParserEvent::HighlightNames(ev) => encoded_highlight_names_len(ev),
        ParserEvent::GrammarLoaded(ev) => {
            let name_len = match checked_str16_len(&ev.name) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            checked_add(2, name_len)
        }
        ParserEvent::LanguageAtResponse(ev) => {
            let name_len = match checked_str16_len(&ev.name) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            checked_add(5, name_len)
        }
        ParserEvent::InjectionRanges(ev) => encoded_injection_ranges_len(ev),
        ParserEvent::FoldRanges(ev) => encoded_fold_ranges_len(ev),
        ParserEvent::IndentResult(_) => Ok(13),
        ParserEvent::TextobjectResult(ev) => Ok(if ev.range.is_some() { 22 } else { 6 }),
        ParserEvent::TextobjectTargetResult(ev) => Ok(if ev.position.is_some() { 14 } else { 6 }),
        ParserEvent::ConcealSpans(ev) => encoded_conceal_spans_len(ev),
        ParserEvent::RequestReparse(_) => Ok(5),
        ParserEvent::MatchItemResult(ev) => Ok(if ev.position.is_some() { 14 } else { 6 }),
        ParserEvent::NodeInfo(ev) => match &ev.info {
            None => Ok(6),
            Some(info) => {
                if info.type_name.len() > MAX_NODE_TYPE_NAME_BYTES {
                    return Err(TooLarge);
                }
                let name_len = match checked_str16_len(&info.type_name) {
                    Ok(v) => v,
                    Err(e) => return Err(e),
                };
                checked_add(22, name_len)
            }
        },
        ParserEvent::DocumentSymbolsResult(ev) => encoded_document_symbols_len(ev),
        ParserEvent::ParseComplete(_) => Ok(9),
        ParserEvent::HighlightLineSpans(ev) => encoded_highlight_line_spans_len(ev),
        ParserEvent::BudgetExceeded(_) => Ok(10),
        ParserEvent::AncestorChainResult(ev) => encoded_ancestor_chain_result_len(ev),
        ParserEvent::LogMessage(ev) => {
            let msg_len = match checked_str16_len(&ev.msg) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            checked_add(2, msg_len)
        }
    }
}

fn encoded_ancestor_chain_result_len(ev: &AncestorChainResult) -> Result<usize, TooLarge> {
    match &ev.ranges {
        None => Ok(5),
        Some(ranges) => {
            if ranges.len() > 0xFFFF_FFFF {
                return Err(TooLarge);
            }
            let bytes = match checked_mul(ranges.len(), 16) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            checked_add(9, bytes)
        }
    }
}

fn encoded_highlight_names_len(ev: &HighlightNames) -> Result<usize, TooLarge> {
    if ev.names.len() > 0xFFFF {
        return Err(TooLarge);
    }
    let mut total = 7usize;
    let mut index = 0;
    while index < ev.names.len() {
        if let Some(name) = ev.names.get(index) {
            let entry = match checked_str16_len(name) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            total = match checked_add(total, entry) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
        }
        index += 1;
    }
    Ok(total)
}

fn encoded_injection_ranges_len(ev: &InjectionRanges) -> Result<usize, TooLarge> {
    if ev.ranges.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let mut total = 9usize;
    let mut index = 0;
    while index < ev.ranges.len() {
        if let Some(range) = ev.ranges.get(index) {
            let lang_len = match checked_str16_len(&range.language) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let entry = match checked_add(8, lang_len) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            total = match checked_add(total, entry) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
        }
        index += 1;
    }
    Ok(total)
}

fn encoded_fold_ranges_len(ev: &FoldRanges) -> Result<usize, TooLarge> {
    if ev.ranges.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let body = match checked_mul(ev.ranges.len(), 8) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    checked_add(13, body)
}

fn encoded_conceal_spans_len(ev: &ConcealSpans) -> Result<usize, TooLarge> {
    if ev.spans.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let mut total = 13usize;
    let mut index = 0;
    while index < ev.spans.len() {
        if let Some(span) = ev.spans.get(index) {
            let rep_len = match checked_str16_len(&span.replacement) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let entry = match checked_add(8, rep_len) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            total = match checked_add(total, entry) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
        }
        index += 1;
    }
    Ok(total)
}

fn encoded_document_symbols_len(ev: &DocumentSymbolsResult) -> Result<usize, TooLarge> {
    if ev.symbols.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let mut total = 9usize;
    let mut index = 0;
    while index < ev.symbols.len() {
        if let Some(sym) = ev.symbols.get(index) {
            let name_len = match checked_str16_len(&sym.name) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let entry = match checked_add(17, name_len) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            total = match checked_add(total, entry) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
        }
        index += 1;
    }
    Ok(total)
}

fn encoded_highlight_line_spans_len(ev: &HighlightLineSpans) -> Result<usize, TooLarge> {
    if ev.lines.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let mut total = 13usize;
    let mut index = 0;
    while index < ev.lines.len() {
        if let Some(records) = ev.lines.get(index) {
            if records.len() > 0xFFFF_FFFF {
                return Err(TooLarge);
            }
            let rec_bytes = match checked_mul(records.len(), LINE_SPAN_RECORD_SIZE) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let line_bytes = match checked_add(4, rec_bytes) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            total = match checked_add(total, line_bytes) {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
        }
        index += 1;
    }
    Ok(total)
}

/// Encodes one `parser_to_beam` event into a preallocated `Vec<u8>` (without `{:packet, 4}` header).
pub fn encode_event(event: &ParserEvent) -> Result<Vec<u8>, EncodeError> {
    let opcode = event.opcode();
    let exact_len = match encoded_event_len(event) {
        Ok(len) => len,
        Err(TooLarge) => {
            return Err(EncodeError {
                opcode,
                offset: 0,
                kind: EncodeErrorKind::TooLarge,
            });
        }
    };
    if exact_len > MAX_PACKET_BYTES {
        return Err(EncodeError {
            opcode,
            offset: exact_len,
            kind: EncodeErrorKind::PacketTooLarge,
        });
    }
    let mut out = Vec::with_capacity(exact_len);
    write_u8(&mut out, opcode);
    match encode_event_body(&mut out, event) {
        Ok(()) => Ok(out),
        Err(TooLarge) => Err(EncodeError {
            opcode,
            offset: out.len(),
            kind: EncodeErrorKind::TooLarge,
        }),
    }
}

/// Appends one encoded `parser_to_beam` event into `out` after reserving its exact byte length.
pub fn encode_event_into(event: &ParserEvent, out: &mut Vec<u8>) -> Result<(), EncodeError> {
    let opcode = event.opcode();
    let exact_len = match encoded_event_len(event) {
        Ok(len) => len,
        Err(TooLarge) => {
            return Err(EncodeError {
                opcode,
                offset: out.len(),
                kind: EncodeErrorKind::TooLarge,
            });
        }
    };
    if exact_len > MAX_PACKET_BYTES {
        return Err(EncodeError {
            opcode,
            offset: out.len(),
            kind: EncodeErrorKind::PacketTooLarge,
        });
    }
    out.reserve(exact_len);
    write_u8(out, opcode);
    match encode_event_body(out, event) {
        Ok(()) => Ok(()),
        Err(TooLarge) => Err(EncodeError {
            opcode,
            offset: out.len(),
            kind: EncodeErrorKind::TooLarge,
        }),
    }
}

/// Encodes `parse_complete` (`0x3F`) into a fixed 9-byte stack array.
#[inline]
pub fn encode_parse_complete_fixed(ev: &ParseComplete) -> [u8; 9] {
    let bid = ev.buffer_id.to_be_bytes();
    let ver = ev.version.to_be_bytes();
    [
        OP_PARSE_COMPLETE,
        bid[0],
        bid[1],
        bid[2],
        bid[3],
        ver[0],
        ver[1],
        ver[2],
        ver[3],
    ]
}

/// Encodes `request_reparse` (`0x3B`) into a fixed 5-byte stack array.
#[inline]
pub fn encode_request_reparse_fixed(ev: &RequestReparse) -> [u8; 5] {
    let bid = ev.buffer_id.to_be_bytes();
    [OP_REQUEST_REPARSE, bid[0], bid[1], bid[2], bid[3]]
}

/// Encodes `budget_exceeded` (`0x45`) into a fixed 10-byte stack array.
#[inline]
pub fn encode_budget_exceeded_fixed(ev: &BudgetExceeded) -> [u8; 10] {
    let bid = ev.buffer_id.to_be_bytes();
    let id = ev.id.to_be_bytes();
    [
        OP_BUDGET_EXCEEDED,
        ev.subject.to_wire(),
        bid[0],
        bid[1],
        bid[2],
        bid[3],
        id[0],
        id[1],
        id[2],
        id[3],
    ]
}

/// Encodes `indent_result` (`0x37`) into a fixed 13-byte stack array.
#[inline]
pub fn encode_indent_result_fixed(ev: &IndentResult) -> [u8; 13] {
    let rid = ev.request_id.to_be_bytes();
    let line = ev.line.to_be_bytes();
    let indent = ev.indent_level.to_be_bytes();
    [
        OP_INDENT_RESULT,
        rid[0],
        rid[1],
        rid[2],
        rid[3],
        line[0],
        line[1],
        line[2],
        line[3],
        indent[0],
        indent[1],
        indent[2],
        indent[3],
    ]
}

/// Encodes the short, unavailable form of `indent_result` (`0x37`).
#[inline]
pub fn encode_indent_unavailable_fixed(request_id: u32) -> [u8; 5] {
    let [a, b, c, d] = request_id.to_be_bytes();
    [OP_INDENT_RESULT, a, b, c, d]
}

/// Encodes `match_item_result` (`0x3C`) into a fixed 14-byte stack buffer, returning `(buf, len)`.
#[inline]
pub fn encode_match_item_result_fixed(ev: &MatchItemResult) -> ([u8; 14], usize) {
    let rid = ev.request_id.to_be_bytes();
    match ev.position {
        Some(pos) => {
            let row = pos.row.to_be_bytes();
            let col = pos.col.to_be_bytes();
            (
                [
                    OP_MATCH_ITEM_RESULT,
                    rid[0],
                    rid[1],
                    rid[2],
                    rid[3],
                    1,
                    row[0],
                    row[1],
                    row[2],
                    row[3],
                    col[0],
                    col[1],
                    col[2],
                    col[3],
                ],
                14,
            )
        }
        None => (
            [
                OP_MATCH_ITEM_RESULT,
                rid[0],
                rid[1],
                rid[2],
                rid[3],
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
            ],
            6,
        ),
    }
}

/// Encodes `textobject_result` (`0x38`) into a fixed 22-byte stack buffer, returning `(buf, len)`.
#[inline]
pub fn encode_textobject_result_fixed(ev: &TextobjectResult) -> ([u8; 22], usize) {
    let rid = ev.request_id.to_be_bytes();
    match ev.range {
        Some(range) => {
            let sr = range.start_row.to_be_bytes();
            let sc = range.start_col.to_be_bytes();
            let er = range.end_row.to_be_bytes();
            let ec = range.end_col.to_be_bytes();
            (
                [
                    OP_TEXTOBJECT_RESULT,
                    rid[0],
                    rid[1],
                    rid[2],
                    rid[3],
                    1,
                    sr[0],
                    sr[1],
                    sr[2],
                    sr[3],
                    sc[0],
                    sc[1],
                    sc[2],
                    sc[3],
                    er[0],
                    er[1],
                    er[2],
                    er[3],
                    ec[0],
                    ec[1],
                    ec[2],
                    ec[3],
                ],
                22,
            )
        }
        None => (
            [
                OP_TEXTOBJECT_RESULT,
                rid[0],
                rid[1],
                rid[2],
                rid[3],
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
            ],
            6,
        ),
    }
}

/// Encodes `textobject_target_result` (`0x39`) into a fixed 14-byte stack buffer, returning `(buf, len)`.
#[inline]
pub fn encode_textobject_target_result_fixed(ev: &TextobjectTargetResult) -> ([u8; 14], usize) {
    let rid = ev.request_id.to_be_bytes();
    match ev.position {
        Some(pos) => {
            let row = pos.row.to_be_bytes();
            let col = pos.col.to_be_bytes();
            (
                [
                    OP_TEXTOBJECT_TARGET_RESULT,
                    rid[0],
                    rid[1],
                    rid[2],
                    rid[3],
                    1,
                    row[0],
                    row[1],
                    row[2],
                    row[3],
                    col[0],
                    col[1],
                    col[2],
                    col[3],
                ],
                14,
            )
        }
        None => (
            [
                OP_TEXTOBJECT_TARGET_RESULT,
                rid[0],
                rid[1],
                rid[2],
                rid[3],
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
            ],
            6,
        ),
    }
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
        ParserEvent::AncestorChainResult(ev) => encode_ancestor_chain_result(out, ev),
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

fn encode_fold_ranges(out: &mut Vec<u8>, ev: &FoldRanges) -> Result<(), TooLarge> {
    if ev.ranges.len() > 0xFFFF_FFFF {
        return Err(TooLarge);
    }
    let bid = ev.buffer_id.to_be_bytes();
    let ver = ev.version.to_be_bytes();
    let cnt = (ev.ranges.len() as u32).to_be_bytes();
    out.extend_from_slice(&[
        bid[0], bid[1], bid[2], bid[3], ver[0], ver[1], ver[2], ver[3], cnt[0], cnt[1], cnt[2],
        cnt[3],
    ]);
    let mut buf = [0u8; 512];
    let mut pos = 0usize;
    let mut index = 0usize;
    while index < ev.ranges.len() {
        let range = &ev.ranges[index];
        let s = range.start_line.to_be_bytes();
        let e = range.end_line.to_be_bytes();
        buf[pos] = s[0];
        buf[pos + 1] = s[1];
        buf[pos + 2] = s[2];
        buf[pos + 3] = s[3];
        buf[pos + 4] = e[0];
        buf[pos + 5] = e[1];
        buf[pos + 6] = e[2];
        buf[pos + 7] = e[3];
        pos += 8;
        if pos == 512 {
            out.extend_from_slice(&buf);
            pos = 0;
        }
        index += 1;
    }
    if pos > 0 {
        out.extend_from_slice(&buf[..pos]);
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

#[inline]
fn encode_document_symbol(out: &mut Vec<u8>, sym: &DocumentSymbol) -> Result<(), TooLarge> {
    let name_len = sym.name.len();
    if name_len > 0xFFFF {
        return Err(TooLarge);
    }
    let nl = (name_len as u16).to_be_bytes();
    out.extend_from_slice(&[sym.kind.to_wire(), nl[0], nl[1]]);
    out.extend_from_slice(&sym.name);
    let sr = sym.start_row.to_be_bytes();
    let sc = sym.start_col.to_be_bytes();
    let er = sym.end_row.to_be_bytes();
    let ec = sym.end_col.to_be_bytes();
    out.extend_from_slice(&[
        sr[0], sr[1], sr[2], sr[3], sc[0], sc[1], sc[2], sc[3], er[0], er[1], er[2], er[3], ec[0],
        ec[1], ec[2], ec[3],
    ]);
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

#[inline]
fn encode_line_span_record(out: &mut Vec<u8>, record: &LineSpanRecord) {
    let sc = record.start_col.to_be_bytes();
    let ec = record.end_col.to_be_bytes();
    let w = record.width.to_be_bytes();
    let cap = record.capture_id.to_be_bytes();
    let pat = record.pattern_index.to_be_bytes();
    let lay = record.layer.to_be_bytes();
    out.extend_from_slice(&[
        sc[0],
        sc[1],
        sc[2],
        sc[3],
        ec[0],
        ec[1],
        ec[2],
        ec[3],
        w[0],
        w[1],
        w[2],
        w[3],
        cap[0],
        cap[1],
        pat[0],
        pat[1],
        lay[0],
        lay[1],
        record.flags,
    ]);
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

fn encode_ancestor_chain_result(
    out: &mut Vec<u8>,
    ev: &AncestorChainResult,
) -> Result<(), TooLarge> {
    write_u32(out, ev.request_id);
    match &ev.ranges {
        None => Ok(()),
        Some(ranges) => {
            match write_count_u32(out, ranges.len()) {
                Ok(()) => {}
                Err(e) => return Err(e),
            }
            encode_ancestor_chain_ranges(out, ranges);
            Ok(())
        }
    }
}

fn encode_ancestor_chain_ranges(out: &mut Vec<u8>, ranges: &[TextRange]) {
    let mut index = 0;
    while index < ranges.len() {
        let range = &ranges[index];
        write_u32(out, range.start_row);
        write_u32(out, range.start_col);
        write_u32(out, range.end_row);
        write_u32(out, range.end_col);
        index += 1;
    }
}

fn encode_log_message(out: &mut Vec<u8>, ev: &LogMessage) -> Result<(), TooLarge> {
    write_u8(out, ev.level.to_wire());
    write_string16(out, &ev.msg)
}
