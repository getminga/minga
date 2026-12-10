//! `begin_frame` (0x10, framing `fixed:13`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `begin_frame` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BeginFrame {
    /// The strictly increasing frame sequence this transaction carries.
    pub frame_seq: u32,
    /// The frame the transaction's deltas assume; zero marks a keyframe.
    pub base_frame_seq: u32,
    /// The generation the frame belongs to.
    pub generation: u32,
}

/// Decodes the body of one `begin_frame` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<BeginFrame, ErrorKind> {
    let f_frame_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_base_frame_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_generation = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(BeginFrame {
        frame_seq: f_frame_seq,
        base_frame_seq: f_base_frame_seq,
        generation: f_generation,
    })
}

#[cfg(test)]
impl BeginFrame {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("FrameSeq", GoldenValue::Int(u64::from(self.frame_seq))),
            (
                "BaseFrameSeq",
                GoldenValue::Int(u64::from(self.base_frame_seq)),
            ),
            ("Generation", GoldenValue::Int(u64::from(self.generation))),
        ])
    }
}
