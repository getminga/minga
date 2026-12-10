//! `gui_text_presentation` (0xA8, framing `fixed:11`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `gui_text_presentation` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiTextPresentation {
    /// The window the snapshot is for.
    pub window_id: u16,
    /// The snapshot's identity.
    pub presentation_id: u64,
}

/// Decodes the body of one `gui_text_presentation` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiTextPresentation, ErrorKind> {
    let f_window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_presentation_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiTextPresentation {
        window_id: f_window_id,
        presentation_id: f_presentation_id,
    })
}

#[cfg(test)]
impl GuiTextPresentation {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("WindowID", GoldenValue::Int(u64::from(self.window_id))),
            ("PresentationID", GoldenValue::Int(self.presentation_id)),
        ])
    }
}
