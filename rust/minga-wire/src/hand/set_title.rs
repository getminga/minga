//! `set_title` (0x16, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `set_title` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetTitle {
    /// The window title, as sent.
    pub title: Vec<u8>,
}

/// Decodes the body of one `set_title` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetTitle, ErrorKind> {
    let f_title = match cursor.read_bytes(cursor.remaining()) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SetTitle { title: f_title })
}

#[cfg(test)]
impl SetTitle {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![("Title", GoldenValue::Bytes(self.title.clone()))])
    }
}
