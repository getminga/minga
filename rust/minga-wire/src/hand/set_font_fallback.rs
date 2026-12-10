//! `set_font_fallback` (0x51, framing `custom`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// One decoded `set_font_fallback` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SetFontFallback {
    /// The fallback families in the order the frontend tries them, each as sent.
    pub families: Vec<Vec<u8>>,
}

/// Decodes the body of one `set_font_fallback` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends, which is where `size` stops.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<SetFontFallback, ErrorKind> {
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    // Each family takes at least its two length bytes.
    if count as usize * 2 > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut families: Vec<Vec<u8>> = Vec::new();
    let mut index = 0;
    while index < count {
        let family = match cursor.read_string16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        families.push(family);
        index += 1;
    }
    Ok(SetFontFallback { families })
}

#[cfg(test)]
impl SetFontFallback {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        let mut families = Vec::new();
        let mut index = 0;
        while index < self.families.len() {
            families.push(GoldenValue::Bytes(self.families[index].clone()));
            index += 1;
        }
        GoldenValue::Map(vec![("Families", GoldenValue::List(families))])
    }
}

/// Moves `cursor` from just after the opcode to the end of one `set_font_fallback` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // `Protocol.encode_set_font_fallback/1`: count:u8, then count names of name_len:u16 + name.
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_family(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

/// Moves past one family name: name_len:u16 + name.
fn skip_family(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}
