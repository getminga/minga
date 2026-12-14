//! Binary decoders for all 20 `beam_to_parser` commands.
//!
//! Written in the pure, Aeneas-friendly subset: at most one loop per function,
//! loops are the last fallible step, multi-read bodies live in helpers, and every
//! counted vector validates `count <= cursor.remaining() / min_entry_bytes` before
//! `Vec::with_capacity`.

use crate::codec::{Cursor, DecodeError, ErrorKind};
use crate::types::{
    CloseBuffer, EDIT_DELTA_MIN_BYTES, EditBuffer, EditDelta, LoadGrammar, OP_CLOSE_BUFFER,
    OP_EDIT_BUFFER, OP_LOAD_GRAMMAR, OP_PARSE_BUFFER, OP_PREPARE_LANGUAGE, OP_QUERY_LANGUAGE_AT,
    OP_REQUEST_DOCUMENT_SYMBOLS, OP_REQUEST_INDENT, OP_REQUEST_MATCH_ITEM,
    OP_REQUEST_STRUCTURAL_NAV, OP_REQUEST_TEXTOBJECT, OP_REQUEST_TEXTOBJECT_TARGET, OP_SET_BUDGET,
    OP_SET_FOLD_QUERY, OP_SET_HIGHLIGHT_QUERY, OP_SET_INDENT_QUERY, OP_SET_INJECTION_QUERY,
    OP_SET_LANGUAGE, OP_SET_TAGS_QUERY, OP_SET_TEXTOBJECT_QUERY, ParseBuffer, ParserCommand,
    PrepareLanguage, QueryLanguageAt, RequestDocumentSymbols, RequestIndent, RequestMatchItem,
    RequestStructuralNav, RequestTextobject, RequestTextobjectTarget, SetBudget, SetFoldQuery,
    SetHighlightQuery, SetIndentQuery, SetInjectionQuery, SetLanguage, SetTagsQuery,
    SetTextobjectQuery, StructuralNavAction, TextobjectDirection, TextobjectKind,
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

fn decode_edit_delta(cursor: &mut Cursor<'_>) -> Result<EditDelta, ErrorKind> {
    let start_byte = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let old_end_byte = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let new_end_byte = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let start_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let start_col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let old_end_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let old_end_col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let new_end_row = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let new_end_col = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(EditDelta {
        start_byte,
        old_end_byte,
        new_end_byte,
        start_row,
        start_col,
        old_end_row,
        old_end_col,
        new_end_row,
        new_end_col,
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
