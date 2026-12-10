//! `gui_window_viewport_delta` (0xA1, framing `sectioned32`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiWindowViewportDelta` and replaces the body of `decode`.
//!
//! The schema describes its sections, but its rows are read through one borrowed buffer (#5398), so it is decoded by hand with `gui_window_content` and `gui_window_rows_delta`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_window_viewport_delta` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowViewportDelta {}

/// Decodes the body of one `gui_window_viewport_delta` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiWindowViewportDelta, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
