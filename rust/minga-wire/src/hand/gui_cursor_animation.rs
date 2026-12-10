//! `gui_cursor_animation` (0x95, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `gui_cursor_animation` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiCursorAnimation {
    /// Whether the cursor animates between positions.
    pub enabled: bool,
}

/// Decodes the body of one `gui_cursor_animation` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiCursorAnimation, ErrorKind> {
    let f_enabled = match cursor.read_u8() {
        Ok(0) => false,
        Ok(1) => true,
        Ok(_) => return Err(ErrorKind::UnknownEnumValue),
        Err(e) => return Err(e),
    };
    Ok(GuiCursorAnimation { enabled: f_enabled })
}

#[cfg(test)]
impl GuiCursorAnimation {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![("Enabled", GoldenValue::Int(u64::from(self.enabled)))])
    }
}
