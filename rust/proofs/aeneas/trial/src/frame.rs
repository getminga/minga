//! `begin_frame` (0x10), the 13-byte message that opens a frame transaction
//! (`docs/PROTOCOL.md`, "Frame Transactions").

use crate::codec::{Cursor, DecodeError, write_u32};

pub const OP_BEGIN_FRAME: u8 = 0x10;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BeginFrame {
    pub frame_seq: u32,
    pub base_frame_seq: u32,
    pub generation: u32,
}

/// Decodes one whole `begin_frame` payload, opcode included.
pub fn decode_begin_frame(bytes: &[u8]) -> Result<BeginFrame, DecodeError> {
    let mut cursor = Cursor::new(bytes);
    let opcode = match cursor.read_u8() {
        Ok(b) => b,
        Err(e) => return Err(e),
    };
    if opcode != OP_BEGIN_FRAME {
        return Err(DecodeError::WrongOpcode);
    }
    let frame_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let base_frame_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if !cursor.is_at_end() {
        return Err(DecodeError::TrailingBytes);
    }
    Ok(BeginFrame {
        frame_seq,
        base_frame_seq,
        generation,
    })
}

/// Appends the 13-byte payload of `message` to `out`.
pub fn encode_begin_frame(message: &BeginFrame, out: &mut Vec<u8>) {
    out.push(OP_BEGIN_FRAME);
    write_u32(out, message.frame_seq);
    write_u32(out, message.base_frame_seq);
    write_u32(out, message.generation);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_what_it_encodes() {
        let message = BeginFrame {
            frame_seq: 7,
            base_frame_seq: 0x0102_0304,
            generation: u32::MAX,
        };
        let mut out = Vec::new();
        encode_begin_frame(&message, &mut out);
        assert_eq!(out.len(), 13);
        assert_eq!(decode_begin_frame(&out), Ok(message));
    }

    #[test]
    fn refuses_short_long_and_foreign_payloads() {
        let mut out = Vec::new();
        encode_begin_frame(
            &BeginFrame {
                frame_seq: 1,
                base_frame_seq: 0,
                generation: 1,
            },
            &mut out,
        );
        assert_eq!(
            decode_begin_frame(&out[..12]),
            Err(DecodeError::UnexpectedEnd)
        );
        assert_eq!(decode_begin_frame(&[]), Err(DecodeError::UnexpectedEnd));
        out.push(0);
        assert_eq!(decode_begin_frame(&out), Err(DecodeError::TrailingBytes));
        out[0] = 0x11;
        assert_eq!(decode_begin_frame(&out), Err(DecodeError::WrongOpcode));
    }
}
