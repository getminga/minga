//! `gui_file_tree` (0x93, framing `len32`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiFileTree` and replaces the body of `decode`.
//!
//! Its `command_fields` entry is marked `prefix = true`: it describes only the leading fields, and `generated::decode::decode_gui_file_tree` reads that prefix and stops.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_file_tree` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiFileTree {}

/// Decodes the body of one `gui_file_tree` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiFileTree, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
