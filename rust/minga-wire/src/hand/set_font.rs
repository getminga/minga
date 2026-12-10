//! `set_font` (0x50, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `SetFont` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `set_font` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SetFont {}

/// Decodes the body of one `set_font` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<SetFont, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `set_font` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // docs/PROTOCOL.md: size:u16, weight:u8, ligatures:u8, name_len:u16, name.
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}
