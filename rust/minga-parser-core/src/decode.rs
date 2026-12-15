//! Binary decoders for all 21 `beam_to_parser` commands.
//!
//! Written in the pure, Aeneas-friendly subset: at most one loop per function,
//! loops are the last fallible step, multi-read bodies live in helpers, and every
//! counted vector validates `count <= cursor.remaining() / min_entry_bytes` before
//! `Vec::with_capacity`.

use crate::codec::{Cursor, DecodeError, ErrorKind};
use crate::types::{
    CloseBuffer, EDIT_DELTA_MIN_BYTES, EditBuffer, EditBufferRef, EditDelta, EditDeltaIter,
    EditDeltaRef, EditDeltaSlice, LoadGrammar, LoadGrammarRef, OP_CLOSE_BUFFER, OP_EDIT_BUFFER,
    OP_LOAD_GRAMMAR, OP_PARSE_BUFFER, OP_PREPARE_LANGUAGE, OP_QUERY_LANGUAGE_AT,
    OP_REQUEST_ANCESTOR_CHAIN, OP_REQUEST_DOCUMENT_SYMBOLS, OP_REQUEST_INDENT,
    OP_REQUEST_MATCH_ITEM, OP_REQUEST_STRUCTURAL_NAV, OP_REQUEST_TEXTOBJECT,
    OP_REQUEST_TEXTOBJECT_TARGET, OP_SET_BUDGET, OP_SET_FOLD_QUERY, OP_SET_HIGHLIGHT_QUERY,
    OP_SET_INDENT_QUERY, OP_SET_INJECTION_QUERY, OP_SET_LANGUAGE, OP_SET_TAGS_QUERY,
    OP_SET_TEXTOBJECT_QUERY, ParseBuffer, ParseBufferRef, ParserCommand, ParserCommandRef,
    PrepareLanguage, PrepareLanguageRef, QueryLanguageAt, RequestAncestorChain,
    RequestDocumentSymbols, RequestIndent, RequestMatchItem, RequestStructuralNav,
    RequestTextobject, RequestTextobjectRef, RequestTextobjectTarget, SetBudget, SetFoldQuery,
    SetFoldQueryRef, SetHighlightQuery, SetHighlightQueryRef, SetIndentQuery, SetIndentQueryRef,
    SetInjectionQuery, SetInjectionQueryRef, SetLanguage, SetLanguageRef, SetTagsQuery,
    SetTagsQueryRef, SetTextobjectQuery, SetTextobjectQueryRef, StructuralNavAction,
    TextobjectDirection, TextobjectKind,
};

/// Decodes a single `beam_to_parser` command that must span the entire `packet`.
///
/// Any unconsumed trailing byte is rejected with `ErrorKind::TrailingBytes`.
pub fn decode_command(packet: &[u8]) -> Result<ParserCommand, DecodeError> {
    let (cmd, end) = match decode_command_at(packet, 0) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if end != packet.len() {
        return Err(DecodeError {
            opcode: Some(cmd.opcode()),
            offset: end,
            kind: ErrorKind::TrailingBytes,
        });
    }
    Ok(cmd)
}

/// Decodes one `beam_to_parser` command starting at `offset` in `packet`, returning the command and end offset.
pub fn decode_command_at(
    packet: &[u8],
    offset: usize,
) -> Result<(ParserCommand, usize), DecodeError> {
    let opcode = match packet.get(offset) {
        Some(&op) => op,
        None => {
            return Err(DecodeError {
                opcode: None,
                offset,
                kind: ErrorKind::UnexpectedEnd,
            });
        }
    };
    if offset == usize::MAX {
        return Err(DecodeError {
            opcode: Some(opcode),
            offset,
            kind: ErrorKind::UnexpectedEnd,
        });
    }
    let mut cursor = Cursor {
        bytes: packet,
        pos: offset + 1,
    };
    match decode_command_body(&mut cursor, opcode) {
        Ok(cmd) => Ok((cmd, cursor.pos)),
        Err(kind) => Err(DecodeError {
            opcode: Some(opcode),
            offset: cursor.pos,
            kind,
        }),
    }
}

/// Decodes every command in a batched packet in FIFO order.
pub fn decode_packet(packet: &[u8]) -> Result<Vec<ParserCommand>, DecodeError> {
    let mut commands = Vec::new();
    let mut offset = 0;
    while offset < packet.len() {
        let (cmd, next_offset) = match decode_command_at(packet, offset) {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        if next_offset <= offset {
            return Err(DecodeError {
                opcode: Some(cmd.opcode()),
                offset,
                kind: ErrorKind::UnexpectedEnd,
            });
        }
        commands.push(cmd);
        offset = next_offset;
    }
    Ok(commands)
}

fn decode_command_body(cursor: &mut Cursor<'_>, opcode: u8) -> Result<ParserCommand, ErrorKind> {
    match opcode {
        OP_SET_LANGUAGE => decode_set_language(cursor),
        OP_PARSE_BUFFER => decode_parse_buffer(cursor),
        OP_SET_HIGHLIGHT_QUERY => decode_set_highlight_query(cursor),
        OP_LOAD_GRAMMAR => decode_load_grammar(cursor),
        OP_SET_INJECTION_QUERY => decode_set_injection_query(cursor),
        OP_QUERY_LANGUAGE_AT => decode_query_language_at(cursor),
        OP_EDIT_BUFFER => decode_edit_buffer(cursor),
        OP_SET_FOLD_QUERY => decode_set_fold_query(cursor),
        OP_SET_INDENT_QUERY => decode_set_indent_query(cursor),
        OP_REQUEST_INDENT => decode_request_indent(cursor),
        OP_SET_TEXTOBJECT_QUERY => decode_set_textobject_query(cursor),
        OP_REQUEST_TEXTOBJECT => decode_request_textobject(cursor),
        OP_CLOSE_BUFFER => decode_close_buffer(cursor),
        OP_REQUEST_MATCH_ITEM => decode_request_match_item(cursor),
        OP_REQUEST_STRUCTURAL_NAV => decode_request_structural_nav(cursor),
        OP_SET_TAGS_QUERY => decode_set_tags_query(cursor),
        OP_REQUEST_TEXTOBJECT_TARGET => decode_request_textobject_target(cursor),
        OP_REQUEST_DOCUMENT_SYMBOLS => decode_request_document_symbols(cursor),
        OP_SET_BUDGET => decode_set_budget(cursor),
        OP_PREPARE_LANGUAGE => decode_prepare_language(cursor),
        OP_REQUEST_ANCESTOR_CHAIN => decode_request_ancestor_chain(cursor),
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownOpcode)
        }
    }
}

fn decode_set_language(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetLanguage(SetLanguage { buffer_id, name }))
}

fn decode_parse_buffer(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let version = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let source = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::ParseBuffer(ParseBuffer {
        buffer_id,
        version,
        source,
    }))
}

fn decode_buffer_query(cursor: &mut Cursor<'_>) -> Result<(u32, Vec<u8>), ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let query = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((buffer_id, query))
}

fn decode_set_highlight_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetHighlightQuery(SetHighlightQuery {
        buffer_id,
        query,
    }))
}

fn decode_set_injection_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetInjectionQuery(SetInjectionQuery {
        buffer_id,
        query,
    }))
}

fn decode_set_fold_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetFoldQuery(SetFoldQuery {
        buffer_id,
        query,
    }))
}

fn decode_set_indent_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetIndentQuery(SetIndentQuery {
        buffer_id,
        query,
    }))
}

fn decode_set_textobject_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetTextobjectQuery(SetTextobjectQuery {
        buffer_id,
        query,
    }))
}

fn decode_set_tags_query(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetTagsQuery(SetTagsQuery {
        buffer_id,
        query,
    }))
}

fn decode_load_grammar(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::LoadGrammar(LoadGrammar { name, path }))
}

fn decode_query_language_at(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let byte_offset = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::QueryLanguageAt(QueryLanguageAt {
        buffer_id,
        request_id,
        byte_offset,
    }))
}

#[inline]
fn read_be_u16(bytes: &[u8], off: usize) -> u16 {
    u16::from_be_bytes([bytes[off], bytes[off + 1]])
}

#[cold]
fn advance_rest_short(rest: &mut &[u8], widths: &[usize]) -> ErrorKind {
    for &w in widths {
        let Some((_, tail)) = rest.split_at_checked(w) else {
            return ErrorKind::UnexpectedEnd;
        };
        *rest = tail;
    }
    ErrorKind::UnexpectedEnd
}

#[inline]
fn read_be_u32(bytes: &[u8], off: usize) -> u32 {
    u32::from_be_bytes([bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]])
}

fn decode_edit_delta(cursor: &mut Cursor<'_>) -> Result<EditDelta, ErrorKind> {
    let hdr = match cursor.read_slice(36) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EditDelta {
        start_byte: read_be_u32(hdr, 0),
        old_end_byte: read_be_u32(hdr, 4),
        new_end_byte: read_be_u32(hdr, 8),
        start_row: read_be_u32(hdr, 12),
        start_col: read_be_u32(hdr, 16),
        old_end_row: read_be_u32(hdr, 20),
        old_end_col: read_be_u32(hdr, 24),
        new_end_row: read_be_u32(hdr, 28),
        new_end_col: read_be_u32(hdr, 32),
        text,
    })
}

fn decode_edit_buffer(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let version = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / EDIT_DELTA_MIN_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut edits = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match decode_edit_delta(cursor) {
            Ok(delta) => edits.push(delta),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(ParserCommand::EditBuffer(EditBuffer {
        buffer_id,
        version,
        edits,
    }))
}

fn decode_request_indent(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let line = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestIndent(RequestIndent {
        buffer_id,
        request_id,
        line,
    }))
}

fn decode_request_textobject(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let capture_name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestTextobject(RequestTextobject {
        buffer_id,
        request_id,
        row,
        col,
        capture_name,
    }))
}

fn decode_close_buffer(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::CloseBuffer(CloseBuffer { buffer_id }))
}

fn decode_request_match_item(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestMatchItem(RequestMatchItem {
        buffer_id,
        request_id,
        row,
        col,
    }))
}

fn decode_request_ancestor_chain(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestAncestorChain(RequestAncestorChain {
        buffer_id,
        request_id,
        row,
        col,
    }))
}

fn decode_structural_nav_action(cursor: &mut Cursor<'_>) -> Result<StructuralNavAction, ErrorKind> {
    let raw = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match StructuralNavAction::from_wire(raw) {
        Some(v) => Ok(v),
        None => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_request_structural_nav(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let action = match decode_structural_nav_action(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestStructuralNav(RequestStructuralNav {
        buffer_id,
        request_id,
        row,
        col,
        action,
    }))
}

fn decode_textobject_kind(cursor: &mut Cursor<'_>) -> Result<TextobjectKind, ErrorKind> {
    let raw = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match TextobjectKind::from_wire(raw) {
        Some(v) => Ok(v),
        None => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_textobject_direction(cursor: &mut Cursor<'_>) -> Result<TextobjectDirection, ErrorKind> {
    let raw = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match TextobjectDirection::from_wire(raw) {
        Some(v) => Ok(v),
        None => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn decode_request_textobject_target(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match decode_textobject_kind(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let direction = match decode_textobject_direction(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestTextobjectTarget(
        RequestTextobjectTarget {
            buffer_id,
            request_id,
            row,
            col,
            kind,
            direction,
            count,
        },
    ))
}

fn decode_request_document_symbols(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let buffer_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let request_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::RequestDocumentSymbols(
        RequestDocumentSymbols {
            buffer_id,
            request_id,
        },
    ))
}

fn decode_set_budget(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let milliseconds = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::SetBudget(SetBudget { milliseconds }))
}

fn decode_prepare_language(cursor: &mut Cursor<'_>) -> Result<ParserCommand, ErrorKind> {
    let name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommand::PrepareLanguage(PrepareLanguage { name }))
}

// ── Zero-copy borrowed command decoders ──

/// Decodes a single `beam_to_parser` command borrowing payload slices from `packet`.
///
/// Any unconsumed trailing byte is rejected with `ErrorKind::TrailingBytes`.
#[inline]
pub fn decode_command_ref<'a>(packet: &'a [u8]) -> Result<ParserCommandRef<'a>, DecodeError> {
    let Some((&opcode, mut rest)) = packet.split_first() else {
        return Err(DecodeError {
            opcode: None,
            offset: 0,
            kind: ErrorKind::UnexpectedEnd,
        });
    };
    match decode_command_ref_body(&mut rest, packet, opcode) {
        Ok(cmd) => {
            if !rest.is_empty() {
                return Err(DecodeError {
                    opcode: Some(cmd.opcode()),
                    offset: packet.len() - rest.len(),
                    kind: ErrorKind::TrailingBytes,
                });
            }
            Ok(cmd)
        }
        Err(kind) => Err(DecodeError {
            opcode: Some(opcode),
            offset: packet.len() - rest.len(),
            kind,
        }),
    }
}

/// Decodes one borrowed `beam_to_parser` command starting at `offset` in `packet`.
#[inline]
pub fn decode_command_ref_at<'a>(
    packet: &'a [u8],
    offset: usize,
) -> Result<(ParserCommandRef<'a>, usize), DecodeError> {
    let Some(at_offset) = packet.get(offset..) else {
        return Err(DecodeError {
            opcode: None,
            offset,
            kind: ErrorKind::UnexpectedEnd,
        });
    };
    let Some((&opcode, mut rest)) = at_offset.split_first() else {
        return Err(DecodeError {
            opcode: None,
            offset,
            kind: ErrorKind::UnexpectedEnd,
        });
    };
    match decode_command_ref_body(&mut rest, at_offset, opcode) {
        Ok(cmd) => Ok((cmd, packet.len() - rest.len())),
        Err(kind) => Err(DecodeError {
            opcode: Some(opcode),
            offset: packet.len() - rest.len(),
            kind,
        }),
    }
}

/// Decodes every command in a batched packet in FIFO order without copying variable payloads.
pub fn decode_packet_ref<'a>(packet: &'a [u8]) -> Result<Vec<ParserCommandRef<'a>>, DecodeError> {
    let mut commands = Vec::new();
    let mut offset = 0;
    while offset < packet.len() {
        let (cmd, next_offset) = match decode_command_ref_at(packet, offset) {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        if next_offset <= offset {
            return Err(DecodeError {
                opcode: Some(cmd.opcode()),
                offset,
                kind: ErrorKind::UnexpectedEnd,
            });
        }
        commands.push(cmd);
        offset = next_offset;
    }
    Ok(commands)
}

#[inline]
fn decode_command_ref_body<'a>(
    rest: &mut &'a [u8],
    opcode_slice: &'a [u8],
    opcode: u8,
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    match opcode {
        OP_SET_LANGUAGE => decode_set_language_ref(rest),
        OP_PARSE_BUFFER => decode_parse_buffer_ref(rest),
        OP_SET_HIGHLIGHT_QUERY => decode_set_highlight_query_ref(rest),
        OP_LOAD_GRAMMAR => decode_load_grammar_ref(rest),
        OP_SET_INJECTION_QUERY => decode_set_injection_query_ref(rest),
        OP_QUERY_LANGUAGE_AT => decode_query_language_at_ref(rest),
        OP_EDIT_BUFFER => decode_edit_buffer_ref(rest),
        OP_SET_FOLD_QUERY => decode_set_fold_query_ref(rest),
        OP_SET_INDENT_QUERY => decode_set_indent_query_ref(rest),
        OP_REQUEST_INDENT => decode_request_indent_ref(rest),
        OP_SET_TEXTOBJECT_QUERY => decode_set_textobject_query_ref(rest),
        OP_REQUEST_TEXTOBJECT => decode_request_textobject_ref(rest),
        OP_CLOSE_BUFFER => decode_close_buffer_ref(rest),
        OP_REQUEST_MATCH_ITEM => decode_request_match_item_ref(rest),
        OP_REQUEST_STRUCTURAL_NAV => decode_request_structural_nav_ref(rest),
        OP_SET_TAGS_QUERY => decode_set_tags_query_ref(rest),
        OP_REQUEST_TEXTOBJECT_TARGET => decode_request_textobject_target_ref(rest),
        OP_REQUEST_DOCUMENT_SYMBOLS => decode_request_document_symbols_ref(rest),
        OP_SET_BUDGET => decode_set_budget_ref(rest),
        OP_PREPARE_LANGUAGE => decode_prepare_language_ref(rest),
        OP_REQUEST_ANCESTOR_CHAIN => decode_request_ancestor_chain_ref(rest),
        _ => {
            *rest = opcode_slice;
            Err(ErrorKind::UnknownOpcode)
        }
    }
}

#[inline]
fn decode_set_language_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<6>() else {
        return Err(advance_rest_short(rest, &[4, 2]));
    };
    let buffer_id = read_be_u32(hdr, 0);
    let name_len = read_be_u16(hdr, 4) as usize;
    let Some((name, tail2)) = tail.split_at_checked(name_len) else {
        *rest = tail;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail2;
    Ok(ParserCommandRef::SetLanguage(SetLanguageRef {
        buffer_id,
        name,
    }))
}

#[inline]
fn decode_parse_buffer_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<12>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4]));
    };
    let buffer_id = read_be_u32(hdr, 0);
    let version = read_be_u32(hdr, 4);
    let source_len = read_be_u32(hdr, 8) as usize;
    let Some((source, tail2)) = tail.split_at_checked(source_len) else {
        *rest = tail;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail2;
    Ok(ParserCommandRef::ParseBuffer(ParseBufferRef {
        buffer_id,
        version,
        source,
    }))
}

#[inline]
fn decode_buffer_query_ref<'a>(rest: &mut &'a [u8]) -> Result<(u32, &'a [u8]), ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<8>() else {
        return Err(advance_rest_short(rest, &[4, 4]));
    };
    let buffer_id = read_be_u32(hdr, 0);
    let query_len = read_be_u32(hdr, 4) as usize;
    let Some((query, tail2)) = tail.split_at_checked(query_len) else {
        *rest = tail;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail2;
    Ok((buffer_id, query))
}

#[inline]
fn decode_set_highlight_query_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetHighlightQuery(SetHighlightQueryRef {
        buffer_id,
        query,
    }))
}

#[inline]
fn decode_set_injection_query_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetInjectionQuery(SetInjectionQueryRef {
        buffer_id,
        query,
    }))
}

#[inline]
fn decode_set_fold_query_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetFoldQuery(SetFoldQueryRef {
        buffer_id,
        query,
    }))
}

#[inline]
fn decode_set_indent_query_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetIndentQuery(SetIndentQueryRef {
        buffer_id,
        query,
    }))
}

#[inline]
fn decode_set_textobject_query_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetTextobjectQuery(
        SetTextobjectQueryRef { buffer_id, query },
    ))
}

#[inline]
fn decode_set_tags_query_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let (buffer_id, query) = match decode_buffer_query_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::SetTagsQuery(SetTagsQueryRef {
        buffer_id,
        query,
    }))
}

#[inline]
fn decode_string16_ref<'a>(rest: &mut &'a [u8]) -> Result<&'a [u8], ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<2>() else {
        return Err(ErrorKind::UnexpectedEnd);
    };
    let len = read_be_u16(hdr, 0) as usize;
    let Some((s, tail2)) = tail.split_at_checked(len) else {
        *rest = tail;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail2;
    Ok(s)
}

#[inline]
fn decode_load_grammar_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let name = match decode_string16_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let path = match decode_string16_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::LoadGrammar(LoadGrammarRef { name, path }))
}

#[inline]
fn decode_query_language_at_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<12>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4]));
    };
    *rest = tail;
    Ok(ParserCommandRef::QueryLanguageAt(QueryLanguageAt {
        buffer_id: read_be_u32(hdr, 0),
        request_id: read_be_u32(hdr, 4),
        byte_offset: read_be_u32(hdr, 8),
    }))
}

impl<'a> EditDeltaSlice<'a> {
    /// Returns the number of edit deltas encoded in this slice.
    #[inline]
    pub fn len(&self) -> usize {
        self.count as usize
    }

    /// Returns `true` when there are no edit deltas.
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    /// Returns a zero-copy iterator yielding each [`EditDeltaRef`] in wire order.
    #[inline]
    pub fn iter(&self) -> EditDeltaIter<'a> {
        EditDeltaIter {
            remaining: self.count,
            wire: self.wire,
        }
    }

    /// Materializes every edit delta into an owned `Vec<EditDelta>`.
    pub fn to_owned_vec(&self) -> Vec<EditDelta> {
        let mut edits = Vec::with_capacity(self.count as usize);
        for delta in self.iter() {
            edits.push(delta.to_owned());
        }
        edits
    }
}

impl<'a> Iterator for EditDeltaIter<'a> {
    type Item = EditDeltaRef<'a>;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        if self.remaining == 0 {
            return None;
        }
        let Some((hdr, after_hdr)) = self.wire.split_first_chunk::<40>() else {
            self.remaining = 0;
            return None;
        };
        let text_len = read_be_u32(hdr, 36) as usize;
        let Some((text, tail)) = after_hdr.split_at_checked(text_len) else {
            self.remaining = 0;
            return None;
        };
        self.wire = tail;
        self.remaining -= 1;
        Some(EditDeltaRef {
            start_byte: read_be_u32(hdr, 0),
            old_end_byte: read_be_u32(hdr, 4),
            new_end_byte: read_be_u32(hdr, 8),
            start_row: read_be_u32(hdr, 12),
            start_col: read_be_u32(hdr, 16),
            old_end_row: read_be_u32(hdr, 20),
            old_end_col: read_be_u32(hdr, 24),
            new_end_row: read_be_u32(hdr, 28),
            new_end_col: read_be_u32(hdr, 32),
            text,
        })
    }

    #[inline]
    fn size_hint(&self) -> (usize, Option<usize>) {
        let rem = self.remaining as usize;
        (rem, Some(rem))
    }
}

impl ExactSizeIterator for EditDeltaIter<'_> {}

#[inline]
fn decode_edit_buffer_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, mut cur)) = rest.split_first_chunk::<10>() else {
        return Err(advance_rest_short(rest, &[4, 4, 2]));
    };
    let buffer_id = read_be_u32(hdr, 0);
    let version = read_be_u32(hdr, 4);
    let count = read_be_u16(hdr, 8);
    let count_usize = count as usize;
    if count_usize > 0 && cur.len() < count_usize * EDIT_DELTA_MIN_BYTES {
        *rest = cur;
        return Err(ErrorKind::CountExceedsWindow);
    }
    let start = cur;
    let mut index = 0usize;
    while index < count_usize {
        let Some((delta_hdr, after_hdr)) = cur.split_first_chunk::<40>() else {
            *rest = cur;
            return Err(advance_rest_short(rest, &[36, 4]));
        };
        let text_len = read_be_u32(delta_hdr, 36) as usize;
        let Some((_, after_text)) = after_hdr.split_at_checked(text_len) else {
            *rest = after_hdr;
            return Err(ErrorKind::UnexpectedEnd);
        };
        cur = after_text;
        index += 1;
    }
    let edits_len = start.len() - cur.len();
    *rest = cur;
    let edits = EditDeltaSlice::from_validated(count, &start[..edits_len]);
    Ok(ParserCommandRef::EditBuffer(EditBufferRef {
        buffer_id,
        version,
        edits,
    }))
}

#[inline]
fn decode_request_indent_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<12>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4]));
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestIndent(RequestIndent {
        buffer_id: read_be_u32(hdr, 0),
        request_id: read_be_u32(hdr, 4),
        line: read_be_u32(hdr, 8),
    }))
}

#[inline]
fn decode_request_textobject_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<18>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4, 4, 2]));
    };
    let name_len = read_be_u16(hdr, 16) as usize;
    let Some((capture_name, tail2)) = tail.split_at_checked(name_len) else {
        *rest = tail;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail2;
    Ok(ParserCommandRef::RequestTextobject(RequestTextobjectRef {
        buffer_id: read_be_u32(hdr, 0),
        request_id: read_be_u32(hdr, 4),
        row: read_be_u32(hdr, 8),
        col: read_be_u32(hdr, 12),
        capture_name,
    }))
}

#[inline]
fn decode_close_buffer_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<4>() else {
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail;
    Ok(ParserCommandRef::CloseBuffer(CloseBuffer {
        buffer_id: read_be_u32(hdr, 0),
    }))
}

#[inline]
fn decode_request_match_item_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<16>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4, 4]));
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestMatchItem(RequestMatchItem {
        buffer_id: read_be_u32(hdr, 0),
        request_id: read_be_u32(hdr, 4),
        row: read_be_u32(hdr, 8),
        col: read_be_u32(hdr, 12),
    }))
}

#[inline]
fn decode_request_ancestor_chain_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<16>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4, 4]));
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestAncestorChain(
        RequestAncestorChain {
            buffer_id: read_be_u32(hdr, 0),
            request_id: read_be_u32(hdr, 4),
            row: read_be_u32(hdr, 8),
            col: read_be_u32(hdr, 12),
        },
    ))
}

#[inline]
fn decode_request_structural_nav_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, after_hdr)) = rest.split_first_chunk::<16>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4, 4]));
    };
    let Some((&action_byte, tail)) = after_hdr.split_first() else {
        *rest = after_hdr;
        return Err(ErrorKind::UnexpectedEnd);
    };
    let Some(action) = StructuralNavAction::from_wire(action_byte) else {
        *rest = after_hdr;
        return Err(ErrorKind::UnknownEnumValue);
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestStructuralNav(
        RequestStructuralNav {
            buffer_id: read_be_u32(hdr, 0),
            request_id: read_be_u32(hdr, 4),
            row: read_be_u32(hdr, 8),
            col: read_be_u32(hdr, 12),
            action,
        },
    ))
}

#[inline]
fn decode_request_textobject_target_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, after_hdr)) = rest.split_first_chunk::<16>() else {
        return Err(advance_rest_short(rest, &[4, 4, 4, 4]));
    };
    let Some((&kind_byte, after_kind)) = after_hdr.split_first() else {
        *rest = after_hdr;
        return Err(ErrorKind::UnexpectedEnd);
    };
    let Some(kind) = TextobjectKind::from_wire(kind_byte) else {
        *rest = after_hdr;
        return Err(ErrorKind::UnknownEnumValue);
    };
    let Some((&dir_byte, after_dir)) = after_kind.split_first() else {
        *rest = after_kind;
        return Err(ErrorKind::UnexpectedEnd);
    };
    let Some(direction) = TextobjectDirection::from_wire(dir_byte) else {
        *rest = after_kind;
        return Err(ErrorKind::UnknownEnumValue);
    };
    let Some((cnt, tail)) = after_dir.split_first_chunk::<2>() else {
        *rest = after_dir;
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestTextobjectTarget(
        RequestTextobjectTarget {
            buffer_id: read_be_u32(hdr, 0),
            request_id: read_be_u32(hdr, 4),
            row: read_be_u32(hdr, 8),
            col: read_be_u32(hdr, 12),
            kind,
            direction,
            count: read_be_u16(cnt, 0),
        },
    ))
}

#[inline]
fn decode_request_document_symbols_ref<'a>(
    rest: &mut &'a [u8],
) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<8>() else {
        return Err(advance_rest_short(rest, &[4, 4]));
    };
    *rest = tail;
    Ok(ParserCommandRef::RequestDocumentSymbols(
        RequestDocumentSymbols {
            buffer_id: read_be_u32(hdr, 0),
            request_id: read_be_u32(hdr, 4),
        },
    ))
}

#[inline]
fn decode_set_budget_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let Some((hdr, tail)) = rest.split_first_chunk::<4>() else {
        return Err(ErrorKind::UnexpectedEnd);
    };
    *rest = tail;
    Ok(ParserCommandRef::SetBudget(SetBudget {
        milliseconds: read_be_u32(hdr, 0),
    }))
}

#[inline]
fn decode_prepare_language_ref<'a>(rest: &mut &'a [u8]) -> Result<ParserCommandRef<'a>, ErrorKind> {
    let name = match decode_string16_ref(rest) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ParserCommandRef::PrepareLanguage(PrepareLanguageRef {
        name,
    }))
}
