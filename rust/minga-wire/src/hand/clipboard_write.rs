//! `clipboard_write` (0x90, framing `len32`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `clipboard_write` target vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipboardTarget {
    /// The general pasteboard (Cmd+C).
    General,
    /// The find pasteboard (Cmd+E).
    Find,
}

impl ClipboardTarget {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<ClipboardTarget> {
        match raw {
            0 => Some(ClipboardTarget::General),
            1 => Some(ClipboardTarget::Find),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            ClipboardTarget::General => 0,
            ClipboardTarget::Find => 1,
        }
    }
}

/// One decoded `clipboard_write` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClipboardWrite {
    /// The pasteboard to write.
    pub target: ClipboardTarget,
    /// The text, as sent.
    pub text: Vec<u8>,
}

/// Decodes the body of one `clipboard_write` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<ClipboardWrite, ErrorKind> {
    let f_target = match cursor.read_u8() {
        Ok(raw) => match ClipboardTarget::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let f_text = match cursor.read_string32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ClipboardWrite {
        target: f_target,
        text: f_text,
    })
}

#[cfg(test)]
impl ClipboardWrite {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("Target", GoldenValue::Int(u64::from(self.target.to_wire()))),
            ("Text", GoldenValue::Bytes(self.text.clone())),
        ])
    }
}
