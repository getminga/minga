//! `register_font` (0x52, framing `custom`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `register_font` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RegisterFont {
    /// The slot the font is registered under.
    pub font_id: u8,
    /// The font family, as sent.
    pub name: Vec<u8>,
}

/// Decodes the body of one `register_font` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends, which is where `size` stops.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<RegisterFont, ErrorKind> {
    let f_font_id = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let f_name = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(RegisterFont {
        font_id: f_font_id,
        name: f_name,
    })
}

#[cfg(test)]
impl RegisterFont {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("FontID", GoldenValue::Int(u64::from(self.font_id))),
            ("Name", GoldenValue::Bytes(self.name.clone())),
        ])
    }
}

/// Moves `cursor` from just after the opcode to the end of one `register_font` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // `Protocol.encode_register_font/2`: font_id:u8, name_len:u16, name.
    match cursor.skip(1) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}
