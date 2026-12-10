//! `set_window_bg` (0x17, framing `fixed:4`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `set_window_bg` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetWindowBg {
    /// Red.
    pub r: u8,
    /// Green.
    pub g: u8,
    /// Blue.
    pub b: u8,
}

/// Decodes the body of one `set_window_bg` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetWindowBg, ErrorKind> {
    let f_r = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_g = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_b = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SetWindowBg {
        r: f_r,
        g: f_g,
        b: f_b,
    })
}

#[cfg(test)]
impl SetWindowBg {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("R", GoldenValue::Int(u64::from(self.r))),
            ("G", GoldenValue::Int(u64::from(self.g))),
            ("B", GoldenValue::Int(u64::from(self.b))),
        ])
    }
}
