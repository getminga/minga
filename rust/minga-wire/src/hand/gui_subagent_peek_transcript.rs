//! `gui_subagent_peek_transcript` (0xB0, framing `len32`).
//!
//! A subagent's transcript in the peek pane. It carries the `gui_agent_transcript` (0x86) payload with its own epoch and base, so the decoding lives in `super::agent_conversation`; see `docs/GUI_PROTOCOL.md` "0xB0: gui_subagent_peek_transcript".

use super::agent_conversation::{Transcript, decode_transcript};
use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_subagent_peek_transcript` command.
pub type GuiSubagentPeekTranscript = Transcript;

/// Decodes the body of one `gui_subagent_peek_transcript` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiSubagentPeekTranscript, ErrorKind> {
    decode_transcript(cursor)
}

/// Test-only: the command as its golden fixtures' `expected` value.
#[cfg(test)]
pub(crate) fn golden(value: &GuiSubagentPeekTranscript) -> crate::generated::golden::GoldenValue {
    super::agent_conversation::golden::transcript(value)
}
