//! `gui_status_bar` (0x76, framing `sectioned`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiStatusBar` and replaces the body of `decode`.
//!
//! The schema describes every section but 9 (`agent`), so the generated section decoders in `generated::decode` (`decode_gui_status_bar_*`) can do most of the work.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_status_bar` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiStatusBar {}

/// Decodes the body of one `gui_status_bar` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiStatusBar, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
