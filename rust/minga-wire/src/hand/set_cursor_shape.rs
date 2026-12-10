//! `set_cursor_shape` (0x15, framing `fixed:2`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written. The BEAM has no encoder for it, so its fixtures come from the protocol docs.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `set_cursor_shape` vocabulary (docs/PROTOCOL.md), sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CursorShape {
    /// A filled cell, for Normal mode.
    Block,
    /// A vertical line, for Insert mode.
    Beam,
    /// A line under the cell, for Replace mode.
    Underline,
}

impl CursorShape {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<CursorShape> {
        match raw {
            0 => Some(CursorShape::Block),
            1 => Some(CursorShape::Beam),
            2 => Some(CursorShape::Underline),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            CursorShape::Block => 0,
            CursorShape::Beam => 1,
            CursorShape::Underline => 2,
        }
    }
}

/// One decoded `set_cursor_shape` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetCursorShape {
    /// The cursor shape.
    pub shape: CursorShape,
}

/// Decodes the body of one `set_cursor_shape` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetCursorShape, ErrorKind> {
    let f_shape = match cursor.read_u8() {
        Ok(raw) => match CursorShape::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    Ok(SetCursorShape { shape: f_shape })
}

#[cfg(test)]
impl SetCursorShape {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![(
            "Shape",
            GoldenValue::Int(u64::from(self.shape.to_wire())),
        )])
    }
}
