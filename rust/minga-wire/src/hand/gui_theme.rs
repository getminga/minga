//! `gui_theme` (0x74, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `GuiTheme` and replaces the body of `decode`.
//!
//! Its `command_fields` entry is marked `prefix = true`: it describes only the leading fields, and `generated::decode::decode_gui_theme` reads that prefix and stops.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_theme` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiTheme {}

/// Decodes the body of one `gui_theme` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiTheme, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_theme` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: count:u8, then count slots of slot_id:u8 + rgb.
    let count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    cursor.skip(count as usize * 4)
}
