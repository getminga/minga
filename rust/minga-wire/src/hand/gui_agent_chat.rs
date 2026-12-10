//! `gui_agent_chat` (0x78, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `GuiAgentChat` and replaces the body of `decode`.
//!
//! The schema describes some of its sections; the generated decoders `decode_gui_agent_chat_*` in `generated::decode` cover those.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_agent_chat` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiAgentChat {}

/// Decodes the body of one `gui_agent_chat` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiAgentChat, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_agent_chat` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: section_count:u8, then sections of id:u8 + len:u16 + body.
    crate::framing::skip_sections(cursor, false)
}
