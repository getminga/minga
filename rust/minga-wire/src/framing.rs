//! Splitting the BEAM's output into packets, and packets into commands.
//!
//! The BEAM writes each packet with a 4-byte big-endian length prefix (Erlang's `{:packet, 4}`), and may batch many commands into one packet (`docs/PROTOCOL.md`, "Framing" and "Batching"). Each opcode declares how its size is read in `docs/protocol_schema.toml`; `Framing` is that declaration.

use crate::codec::{Cursor, DecodeError, ErrorKind};
use crate::generated::{command, opcodes};

/// The largest packet a frontend accepts. Both shipped frontends reject a larger length prefix before allocating (`docs/PROTOCOL.md`, "64 MiB").
pub const MAX_PACKET_BYTES: usize = 64 * 1024 * 1024;

/// How an opcode's size is read from the wire, as `docs/protocol_schema.toml` declares it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Framing {
    /// Exactly this many bytes, opcode included.
    Fixed(usize),
    /// The opcode, a u16 body length, then the body.
    Len16,
    /// The opcode, a u32 body length, then the body.
    Len32,
    /// The opcode, a u8 section count, then sections of `id:u8 + len:u16 + body`.
    Sectioned,
    /// The opcode, a u8 section count, then sections of `id:u8 + len:u32 + body`.
    Sectioned32,
    /// Only the opcode's own decoder knows where it ends.
    Custom,
}

impl Framing {
    /// The bytes before the body: the opcode and any length. A sectioned body starts at its section count.
    pub fn header_len(self) -> usize {
        match self {
            Framing::Fixed(_) => 1,
            Framing::Len16 => 3,
            Framing::Len32 => 5,
            Framing::Sectioned => 1,
            Framing::Sectioned32 => 1,
            Framing::Custom => 1,
        }
    }
}

/// Where one packet's body sits in a stream, without its length prefix.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PacketSpan {
    pub start: usize,
    pub end: usize,
}

/// Where one command sits in a packet, opcode included.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommandSpan {
    pub opcode: u8,
    pub start: usize,
    pub end: usize,
}

impl CommandSpan {
    /// The schema name of the command's opcode, or `None` for an opcode the schema does not have.
    pub fn name(&self) -> Option<&'static str> {
        opcodes::beam_to_frontend_name(self.opcode)
    }
}

/// Reads the packet that starts at `offset` in `stream`.
///
/// A length over `MAX_PACKET_BYTES` is refused from the prefix alone, before anything is allocated or read. The error names the packet's first opcode when that byte is in `stream`.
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
    let opcode = if start < stream.len() {
        Some(stream[start])
    } else {
        None
    };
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

/// Splits a whole stream into packets, stopping at the first one that is truncated or too large.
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

/// Finds where the command that starts at `offset` in `packet` ends, and names its opcode.
pub fn next_command(packet: &[u8], offset: usize) -> Result<CommandSpan, DecodeError> {
    match command::command_end(packet, offset) {
        Ok(end) => Ok(CommandSpan {
            opcode: packet[offset],
            start: offset,
            end,
        }),
        Err(e) => Err(e),
    }
}

/// Splits a whole packet into commands, stopping at the first one whose size cannot be read.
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

/// The end of a command whose framing gives its size without decoding it. `offset` is the command's opcode byte.
pub fn known_end(
    packet: &[u8],
    offset: usize,
    opcode: u8,
    framing: Framing,
) -> Result<usize, DecodeError> {
    // No byte can follow the last offset there is; refusing it here keeps `offset + 1` from wrapping.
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
    match skip_body(&mut cursor, framing) {
        Ok(()) => Ok(cursor.pos),
        Err(kind) => Err(DecodeError {
            opcode: Some(opcode),
            offset: cursor.pos,
            kind,
        }),
    }
}

/// Moves `cursor` from just after an opcode past the rest of its command, as `framing` sizes it.
fn skip_body(cursor: &mut Cursor<'_>, framing: Framing) -> Result<(), ErrorKind> {
    match framing {
        // A fixed size counts the opcode, so a size of 0 cannot be met.
        Framing::Fixed(0) => Err(ErrorKind::UnexpectedEnd),
        Framing::Fixed(size) => cursor.skip(size - 1),
        Framing::Len16 => match cursor.read_u16() {
            Ok(len) => cursor.skip(len as usize),
            Err(e) => Err(e),
        },
        Framing::Len32 => match cursor.read_u32() {
            Ok(len) => cursor.skip(len as usize),
            Err(e) => Err(e),
        },
        Framing::Sectioned => skip_sections(cursor, false),
        Framing::Sectioned32 => skip_sections(cursor, true),
        Framing::Custom => Err(ErrorKind::UnknownOpcode),
    }
}

/// Moves past a section count and every section after it. `wide` selects u32 section lengths.
pub fn skip_sections(cursor: &mut Cursor<'_>, wide: bool) -> Result<(), ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_section(cursor, wide) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

/// Moves past one section: its id, its length and its body.
fn skip_section(cursor: &mut Cursor<'_>, wide: bool) -> Result<(), ErrorKind> {
    match cursor.read_u8() {
        Ok(_) => {}
        Err(e) => return Err(e),
    }
    let len = if wide {
        match cursor.read_u32() {
            Ok(v) => v as usize,
            Err(e) => return Err(e),
        }
    } else {
        match cursor.read_u16() {
            Ok(v) => v as usize,
            Err(e) => return Err(e),
        }
    };
    cursor.skip(len)
}

/// Reads one section header and returns its id and a cursor over its body. `cursor` moves past the section.
pub fn next_section<'a>(
    cursor: &mut Cursor<'a>,
    wide: bool,
) -> Result<(u8, Cursor<'a>), ErrorKind> {
    let id = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let len = if wide {
        match cursor.read_u32() {
            Ok(v) => v as usize,
            Err(e) => return Err(e),
        }
    } else {
        match cursor.read_u16() {
            Ok(v) => v as usize,
            Err(e) => return Err(e),
        }
    };
    let section = match cursor.window(len) {
        Ok(w) => w,
        Err(e) => return Err(e),
    };
    cursor.pos += len;
    Ok((id, section))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn prefixed(body: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        crate::codec::write_u32(&mut out, body.len() as u32);
        out.extend_from_slice(body);
        out
    }

    #[test]
    fn a_stream_splits_into_its_packets() {
        let mut stream = prefixed(&[0x14]);
        stream.extend(prefixed(&[0x15, 2, 0x19, 1]));
        stream.extend(prefixed(&[]));
        let packets = split_packets(&stream).unwrap();
        assert_eq!(
            packets,
            vec![
                PacketSpan { start: 4, end: 5 },
                PacketSpan { start: 9, end: 13 },
                PacketSpan { start: 17, end: 17 }
            ]
        );
        let commands = split_commands(&stream[9..13]).unwrap();
        let names: Vec<_> = commands.iter().map(|c| c.name()).collect();
        assert_eq!(
            names,
            vec![Some("set_cursor_shape"), Some("set_link_cursor")]
        );
    }

    #[test]
    fn a_truncated_packet_names_its_opcode_and_where_the_stream_ended() {
        let stream = prefixed(&[0x10, 0, 0, 0, 1]);
        let err = next_packet(&stream[..7], 0).unwrap_err();
        assert_eq!(
            err,
            DecodeError {
                opcode: Some(0x10),
                offset: 7,
                kind: ErrorKind::UnexpectedEnd
            }
        );
        let err = next_packet(&stream[..3], 0).unwrap_err();
        assert_eq!(
            err,
            DecodeError {
                opcode: None,
                offset: 0,
                kind: ErrorKind::UnexpectedEnd
            }
        );
    }

    #[test]
    fn an_oversized_length_is_refused_from_the_prefix_alone() {
        // Only the prefix and the opcode exist: the 64 MiB + 1 body is never read or allocated.
        let mut stream = Vec::new();
        crate::codec::write_u32(&mut stream, (MAX_PACKET_BYTES + 1) as u32);
        stream.push(0x80);
        let err = next_packet(&stream, 0).unwrap_err();
        assert_eq!(
            err,
            DecodeError {
                opcode: Some(0x80),
                offset: 0,
                kind: ErrorKind::PacketTooLarge
            }
        );
        let mut at_limit = Vec::new();
        crate::codec::write_u32(&mut at_limit, MAX_PACKET_BYTES as u32);
        assert_eq!(
            next_packet(&at_limit, 0).unwrap_err().kind,
            ErrorKind::UnexpectedEnd
        );
    }

    #[test]
    fn a_truncated_command_names_its_opcode_and_offset() {
        // begin_frame is fixed at 13 bytes; this one has 4, so its 12-byte body is missing from byte 3.
        let packet = [0x15, 1, 0x10, 0, 0, 0];
        let err = split_commands(&packet).unwrap_err();
        assert_eq!(
            err,
            DecodeError {
                opcode: Some(0x10),
                offset: 3,
                kind: ErrorKind::UnexpectedEnd
            }
        );
        // A len32 command whose length runs past the packet.
        let packet = [0xB7, 0, 0, 0, 9, 1];
        let err = split_commands(&packet).unwrap_err();
        assert_eq!(err.opcode, Some(0xB7));
        assert_eq!(err.kind, ErrorKind::UnexpectedEnd);
    }

    #[test]
    fn a_size_that_cannot_be_met_is_refused_without_wrapping() {
        // A fixed size counts its opcode, so 0 can never be met.
        assert_eq!(
            known_end(&[0x15, 0], 0, 0x15, Framing::Fixed(0)),
            Err(DecodeError {
                opcode: Some(0x15),
                offset: 1,
                kind: ErrorKind::UnexpectedEnd
            })
        );
        assert_eq!(
            known_end(&[0x15], usize::MAX, 0x15, Framing::Fixed(1)),
            Err(DecodeError {
                opcode: Some(0x15),
                offset: usize::MAX,
                kind: ErrorKind::UnexpectedEnd
            })
        );
        assert_eq!(known_end(&[0x15, 0], 0, 0x15, Framing::Fixed(2)), Ok(2));
    }

    #[test]
    fn an_unknown_opcode_below_0x90_stops_the_packet_and_one_above_is_skipped() {
        assert_eq!(
            split_commands(&[0x0F]).unwrap_err(),
            DecodeError {
                opcode: Some(0x0F),
                offset: 0,
                kind: ErrorKind::UnknownOpcode
            }
        );
        // GUI_PROTOCOL.md: an unknown opcode at or above 0x90 carries a u16 length, so it can be skipped.
        let commands = split_commands(&[0xFE, 0, 2, 7, 7, 0x14]).unwrap();
        assert_eq!(commands.len(), 2);
        assert_eq!(commands[0].name(), None);
        assert_eq!(commands[1].name(), Some("renderer_shutdown"));
    }
}
