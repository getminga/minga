//! `gui_extension_runtime` (0xA3, framing `len32`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `gui_extension_runtime` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiExtensionRuntime {
    /// The extension, as sent.
    pub extension_id: Vec<u8>,
    /// The channel, as sent.
    pub channel: Vec<u8>,
    /// The extension's bytes, unchanged.
    pub payload: Vec<u8>,
}

/// Decodes the body of one `gui_extension_runtime` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiExtensionRuntime, ErrorKind> {
    let f_extension_id = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_channel = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_payload = match cursor.read_bytes(cursor.remaining()) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiExtensionRuntime {
        extension_id: f_extension_id,
        channel: f_channel,
        payload: f_payload,
    })
}

#[cfg(test)]
impl GuiExtensionRuntime {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("ExtensionID", GoldenValue::Bytes(self.extension_id.clone())),
            ("Channel", GoldenValue::Bytes(self.channel.clone())),
            ("Payload", GoldenValue::Bytes(self.payload.clone())),
        ])
    }
}
