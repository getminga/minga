//! `gui_window_content` (0x80, framing `len32`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiWindowContent` and replaces the body of `decode`.
//!
//! Its rows are read through one borrowed buffer (#5398). The generated section decoders in `generated::decode` (`decode_gui_window_content_*`) cover its other sections.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_window_content` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowContent {}

/// Decodes the body of one `gui_window_content` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiWindowContent, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
