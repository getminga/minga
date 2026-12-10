//! `gui_window_overlay_delta` (0xA0, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `GuiWindowOverlayDelta` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_window_overlay_delta` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowOverlayDelta {}

/// Decodes the body of one `gui_window_overlay_delta` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiWindowOverlayDelta, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_window_overlay_delta` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: window_id:u16, content_epoch:u32, flags:u8, cursor_row:u16, cursor_col:u16, cursor_shape:u8, then local_row:u16 + rgb when flags bit 1 is set, accessibility_cursor_utf16:u32, then the 0x06 document-highlight section payload when flags bit 2 is set.
    match cursor.skip(6) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let fixed = if flags & 0x02 != 0 { 5 + 5 + 4 } else { 5 + 4 };
    match cursor.skip(fixed) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    if flags & 0x04 != 0 {
        match crate::generated::decode::decode_gui_window_content_document_highlights(cursor) {
            Ok(_) => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}
