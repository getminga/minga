//! `gui_subagent_peek_transcript` (0xB0, framing `len32`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because its framing gives its size. The ticket that writes the decoder edits only this module: it adds the fields to `GuiSubagentPeekTranscript` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_subagent_peek_transcript` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiSubagentPeekTranscript {}

/// Decodes the body of one `gui_subagent_peek_transcript` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiSubagentPeekTranscript, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}
