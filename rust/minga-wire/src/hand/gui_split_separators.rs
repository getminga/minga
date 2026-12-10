//! `gui_split_separators` (0x84, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `GuiSplitSeparators` and replaces the body of `decode`.
//!
//! Its `command_fields` entry is marked `prefix = true`: it describes only the leading fields, and `generated::decode::decode_gui_split_separators` reads that prefix and stops.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_split_separators` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiSplitSeparators {}

/// Decodes the body of one `gui_split_separators` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiSplitSeparators, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_split_separators` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: border rgb, vertical_count:u8 and verticals of 6 bytes, horizontal_count:u8 and horizontals of 6 bytes.
    match cursor.skip(3) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let verticals = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match cursor.skip(verticals as usize * 6) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let horizontals = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    cursor.skip(horizontals as usize * 6)
}
