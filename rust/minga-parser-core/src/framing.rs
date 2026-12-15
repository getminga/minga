//! Packet4 stream framing and command boundary splitting for the parser Port protocol.
//!
//! Matches Erlang's `{:packet, 4}` framing (`docs/PROTOCOL.md`): each packet starts with a
//! 4-byte big-endian payload length and is capped at `MAX_PACKET_BYTES` (64 MiB) before
//! anything is allocated or read.

use crate::codec::{
    Cursor, DecodeError, EncodeError, EncodeErrorKind, ErrorKind, write_bytes, write_u32,
};
use crate::types::{
    EDIT_DELTA_MIN_BYTES, OP_CLOSE_BUFFER, OP_EDIT_BUFFER, OP_LOAD_GRAMMAR, OP_PARSE_BUFFER,
    OP_PREPARE_LANGUAGE, OP_QUERY_LANGUAGE_AT, OP_REQUEST_ANCESTOR_CHAIN,
    OP_REQUEST_DOCUMENT_SYMBOLS, OP_REQUEST_INDENT, OP_REQUEST_MATCH_ITEM,
    OP_REQUEST_STRUCTURAL_NAV, OP_REQUEST_TEXTOBJECT, OP_REQUEST_TEXTOBJECT_TARGET, OP_SET_BUDGET,
    OP_SET_FOLD_QUERY, OP_SET_HIGHLIGHT_QUERY, OP_SET_INDENT_QUERY, OP_SET_INJECTION_QUERY,
    OP_SET_LANGUAGE, OP_SET_TAGS_QUERY, OP_SET_TEXTOBJECT_QUERY,
};

/// The largest packet accepted on the parser Port wire (64 MiB).
pub const MAX_PACKET_BYTES: usize = 64 * 1024 * 1024;

/// Byte span of one packet body in a stream, excluding its 4-byte length prefix.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PacketSpan {
    pub start: usize,
    pub end: usize,
}

/// Byte span of one parser command inside a packet, opcode included.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommandSpan {
    pub opcode: u8,
    pub start: usize,
    pub end: usize,
}

/// Reads the packet header at `offset` in `stream` and validates its bounds without allocating.
pub fn next_packet(stream: &[u8], offset: usize) -> Result<PacketSpan, DecodeError> {
    let mut cursor = Cursor {
        bytes: stream,
        pos: offset,
    };
    let len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(kind) => {
            return Err(DecodeError {
                opcode: None,
                offset,
                kind,
            });
        }
    };
    let start = offset + 4;
    let opcode = stream.get(start).copied();
    if len > MAX_PACKET_BYTES {
        return Err(DecodeError {
            opcode,
            offset,
            kind: ErrorKind::PacketTooLarge,
        });
    }
    if len > cursor.remaining() {
        return Err(DecodeError {
            opcode,
            offset: stream.len(),
            kind: ErrorKind::UnexpectedEnd,
        });
    }
    Ok(PacketSpan {
        start,
        end: start + len,
    })
}

/// Splits a stream of `{:packet, 4}` frames into packet body spans.
pub fn split_packets(stream: &[u8]) -> Result<Vec<PacketSpan>, DecodeError> {
    let mut packets = Vec::new();
    let mut offset = 0;
    while offset < stream.len() {
        match next_packet(stream, offset) {
            Ok(span) => {
                offset = span.end;
                packets.push(span);
            }
            Err(e) => return Err(e),
        }
    }
    Ok(packets)
}

/// Wraps `payload` in a 4-byte big-endian `{:packet, 4}` header.
pub fn encode_packet(payload: &[u8]) -> Result<Vec<u8>, EncodeError> {
    let first_opcode = if payload.is_empty() { 0 } else { payload[0] };
    if payload.len() > MAX_PACKET_BYTES {
        return Err(EncodeError {
            opcode: first_opcode,
            offset: 0,
            kind: EncodeErrorKind::PacketTooLarge,
        });
    }
    if payload.len() > u32::MAX as usize || payload.len() > usize::MAX - 4 {
        return Err(EncodeError {
            opcode: first_opcode,
            offset: 0,
            kind: EncodeErrorKind::TooLarge,
        });
    }
    let mut out = Vec::with_capacity(4 + payload.len());
    write_u32(&mut out, payload.len() as u32);
    write_bytes(&mut out, payload);
    Ok(out)
}

/// Appends `payload` wrapped in a 4-byte big-endian `{:packet, 4}` header into `out`.
pub fn encode_packet_into(payload: &[u8], out: &mut Vec<u8>) -> Result<(), EncodeError> {
    let first_opcode = if payload.is_empty() { 0 } else { payload[0] };
    if payload.len() > MAX_PACKET_BYTES {
        return Err(EncodeError {
            opcode: first_opcode,
            offset: 0,
            kind: EncodeErrorKind::PacketTooLarge,
        });
    }
    if payload.len() > u32::MAX as usize || payload.len() > usize::MAX - 4 {
        return Err(EncodeError {
            opcode: first_opcode,
            offset: 0,
            kind: EncodeErrorKind::TooLarge,
        });
    }
    out.reserve(4 + payload.len());
    write_u32(out, payload.len() as u32);
    write_bytes(out, payload);
    Ok(())
}

/// Finds where the parser command starting at `offset` in `packet` ends.
pub fn next_command(packet: &[u8], offset: usize) -> Result<CommandSpan, DecodeError> {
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
    // Avoid wrapping `offset + 1`.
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
    match skip_command_body(&mut cursor, opcode) {
        Ok(()) => Ok(CommandSpan {
            opcode,
            start: offset,
            end: cursor.pos,
        }),
        Err(kind) => Err(DecodeError {
            opcode: Some(opcode),
            offset: cursor.pos,
            kind,
        }),
    }
}

/// Splits a batched packet into individual `beam_to_parser` command spans.
pub fn split_commands(packet: &[u8]) -> Result<Vec<CommandSpan>, DecodeError> {
    let mut commands = Vec::new();
    let mut offset = 0;
    while offset < packet.len() {
        match next_command(packet, offset) {
            Ok(span) => {
                offset = span.end;
                commands.push(span);
            }
            Err(e) => return Err(e),
        }
    }
    Ok(commands)
}

fn skip_command_body(cursor: &mut Cursor<'_>, opcode: u8) -> Result<(), ErrorKind> {
    match opcode {
        OP_SET_LANGUAGE => skip_u32_then_str16(cursor),
        OP_PARSE_BUFFER => skip_u32_u32_then_str32(cursor),
        OP_SET_HIGHLIGHT_QUERY
        | OP_SET_INJECTION_QUERY
        | OP_SET_FOLD_QUERY
        | OP_SET_INDENT_QUERY
        | OP_SET_TEXTOBJECT_QUERY
        | OP_SET_TAGS_QUERY => skip_u32_then_str32(cursor),
        OP_LOAD_GRAMMAR => skip_two_str16(cursor),
        OP_QUERY_LANGUAGE_AT | OP_REQUEST_INDENT => cursor.skip(12),
        OP_EDIT_BUFFER => skip_edit_buffer_body(cursor),
        OP_REQUEST_TEXTOBJECT => skip_four_u32_then_str16(cursor),
        OP_CLOSE_BUFFER | OP_SET_BUDGET => cursor.skip(4),
        OP_REQUEST_MATCH_ITEM | OP_REQUEST_ANCESTOR_CHAIN => cursor.skip(16),
        OP_REQUEST_STRUCTURAL_NAV => cursor.skip(17),
        OP_REQUEST_TEXTOBJECT_TARGET => cursor.skip(20),
        OP_REQUEST_DOCUMENT_SYMBOLS => cursor.skip(8),
        OP_PREPARE_LANGUAGE => skip_str16(cursor),
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownOpcode)
        }
    }
}

fn skip_str16(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let len = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    cursor.skip(len)
}

fn skip_two_str16(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match skip_str16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip_str16(cursor)
}

fn skip_u32_then_str16(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip_str16(cursor)
}

fn skip_u32_then_str32(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    cursor.skip(len)
}

fn skip_u32_u32_then_str32(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(8) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    cursor.skip(len)
}

fn skip_four_u32_then_str16(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(16) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    skip_str16(cursor)
}

fn skip_edit_buffer_body(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(8) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let edit_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if edit_count > cursor.remaining() / EDIT_DELTA_MIN_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut index = 0;
    while index < edit_count {
        match skip_one_edit_delta(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_one_edit_delta(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(36) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let text_len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    cursor.skip(text_len)
}
