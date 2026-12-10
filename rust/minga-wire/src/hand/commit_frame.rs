//! `commit_frame` (0x11, framing `fixed:9`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `commit_frame` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CommitFrame {
    /// The frame sequence of the `begin_frame` this commit closes.
    pub frame_seq: u32,
    /// The input correlation sequence this frame answers; zero means none.
    pub input_seq: u32,
}

/// Decodes the body of one `commit_frame` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<CommitFrame, ErrorKind> {
    let f_frame_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_input_seq = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(CommitFrame {
        frame_seq: f_frame_seq,
        input_seq: f_input_seq,
    })
}

#[cfg(test)]
impl CommitFrame {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("FrameSeq", GoldenValue::Int(u64::from(self.frame_seq))),
            ("InputSeq", GoldenValue::Int(u64::from(self.input_seq))),
        ])
    }
}
