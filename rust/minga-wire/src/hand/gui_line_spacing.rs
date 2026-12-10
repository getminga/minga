//! `gui_line_spacing` (0x92, framing `len16`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiLineSpacing` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_line_spacing` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiLineSpacing {}

/// Decodes the body of one `gui_line_spacing` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiLineSpacing, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
