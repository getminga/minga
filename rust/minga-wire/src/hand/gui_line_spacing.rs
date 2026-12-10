//! `gui_line_spacing` (0x92, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `gui_line_spacing` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiLineSpacing {
    /// Line spacing times 100; 100 is single spacing.
    pub spacing_x100: u16,
}

/// Decodes the body of one `gui_line_spacing` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiLineSpacing, ErrorKind> {
    let f_spacing_x100 = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiLineSpacing {
        spacing_x100: f_spacing_x100,
    })
}

#[cfg(test)]
impl GuiLineSpacing {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![(
            "SpacingX100",
            GoldenValue::Int(u64::from(self.spacing_x100)),
        )])
    }
}
