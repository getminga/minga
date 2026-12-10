//! `set_font_fallback` (0x51, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `SetFontFallback` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `set_font_fallback` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SetFontFallback {}

/// Decodes the body of one `set_font_fallback` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<SetFontFallback, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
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
        match cursor.read_u16() {
            Ok(len) => match cursor.skip(len as usize) {
                Ok(()) => {}
                Err(e) => return Err(e),
            },
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}
