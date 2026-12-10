//! `protocol_error` (0x18, framing `len16`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `protocol_error` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProtocolError {
    /// The reason, as sent. Checking UTF-8 is the model's job.
    pub message: Vec<u8>,
}

/// Decodes the body of one `protocol_error` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<ProtocolError, ErrorKind> {
    let f_message = match cursor.read_bytes(cursor.remaining()) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(ProtocolError { message: f_message })
}

#[cfg(test)]
impl ProtocolError {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![("Message", GoldenValue::Bytes(self.message.clone()))])
    }
}
