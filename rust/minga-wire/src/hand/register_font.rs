//! `register_font` (0x52, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `RegisterFont` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `register_font` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RegisterFont {}

/// Decodes the body of one `register_font` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<RegisterFont, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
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
