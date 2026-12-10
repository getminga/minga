//! `presentation_target` (0x1B, framing `fixed:16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `presentation_target` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PresentationTarget {
    /// The opaque, core-local identity of the semantic target.
    pub token: u64,
    /// The window the target is in.
    pub window_id: u16,
    /// The application revision the snapshot was built at.
    pub revision: u32,
    /// Whether the target needs keyboard focus.
    pub focus_required: bool,
}

/// Decodes the body of one `presentation_target` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<PresentationTarget, ErrorKind> {
    let f_token = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_revision = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_focus_required = match cursor.read_u8() {
        Ok(0) => false,
        Ok(1) => true,
        Ok(_) => return Err(ErrorKind::UnknownEnumValue),
        Err(e) => return Err(e),
    };
    Ok(PresentationTarget {
        token: f_token,
        window_id: f_window_id,
        revision: f_revision,
        focus_required: f_focus_required,
    })
}

#[cfg(test)]
impl PresentationTarget {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("Token", GoldenValue::Int(self.token)),
            ("WindowID", GoldenValue::Int(u64::from(self.window_id))),
            ("Revision", GoldenValue::Int(u64::from(self.revision))),
            (
                "FocusRequired",
                GoldenValue::Int(u64::from(self.focus_required)),
            ),
        ])
    }
}
