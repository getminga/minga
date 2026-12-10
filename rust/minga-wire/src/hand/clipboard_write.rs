//! `clipboard_write` (0x90, framing `len32`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `ClipboardWrite` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `clipboard_write` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ClipboardWrite {}

/// Decodes the body of one `clipboard_write` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<ClipboardWrite, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
