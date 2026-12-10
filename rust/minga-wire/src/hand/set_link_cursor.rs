//! `set_link_cursor` (0x19, framing `fixed:2`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `set_link_cursor` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetLinkCursor {
    /// Whether a navigable symbol is under the pointer.
    pub active: bool,
}

/// Decodes the body of one `set_link_cursor` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetLinkCursor, ErrorKind> {
    let f_active = match cursor.read_u8() {
        Ok(0) => false,
        Ok(1) => true,
        Ok(_) => return Err(ErrorKind::UnknownEnumValue),
        Err(e) => return Err(e),
    };
    Ok(SetLinkCursor { active: f_active })
}

#[cfg(test)]
impl SetLinkCursor {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![("Active", GoldenValue::Int(u64::from(self.active)))])
    }
}
