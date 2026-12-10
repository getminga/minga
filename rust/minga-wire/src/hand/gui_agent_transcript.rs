//! `gui_agent_transcript` (0x86, framing `len32`).
//!
//! The resident agent-chat transcript, in full-replace or append form. The payload is shared with `gui_subagent_peek_transcript`, so the decoding lives in `super::agent_conversation`; see `docs/GUI_PROTOCOL.md` "0x86 — gui_agent_transcript".

use super::agent_conversation::{Transcript, decode_transcript};
use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_agent_transcript` command.
pub type GuiAgentTranscript = Transcript;

/// Decodes the body of one `gui_agent_transcript` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiAgentTranscript, ErrorKind> {
    decode_transcript(cursor)
}

/// Test-only: the command as its golden fixtures' `expected` value.
#[cfg(test)]
pub(crate) fn golden(value: &GuiAgentTranscript) -> crate::generated::golden::GoldenValue {
    super::agent_conversation::golden::transcript(value)
}
