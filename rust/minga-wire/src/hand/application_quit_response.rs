//! `application_quit_response` (0x1A, framing `len16`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `ApplicationQuitResponse` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `application_quit_response` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ApplicationQuitResponse {}

/// Decodes the body of one `application_quit_response` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<ApplicationQuitResponse, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
