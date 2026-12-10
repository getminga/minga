//! `gui_picker_preview` (0x7D, framing `custom`).
//!
//! The schema does not describe all of this opcode, so its decoder is hand-written. Until it lands, `decode` returns `ErrorKind::NotDecodedYet`. A packet still splits past this command, because `size` reads where it ends. The ticket that writes the decoder edits only this module: it adds the fields to `GuiPickerPreview` and replaces the body of `decode`.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_picker_preview` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiPickerPreview {}

/// Decodes the body of one `gui_picker_preview` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(_cursor: &mut Cursor<'_>) -> Result<GuiPickerPreview, ErrorKind> {
    Err(ErrorKind::NotDecodedYet)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_picker_preview` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: visible:u8, and when visible line_count:u16, each line segment_count:u8, each segment fg:rgb + flags:u8 + text:string16.
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    let line_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut line = 0;
    while line < line_count {
        match size_line(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        line += 1;
    }
    Ok(())
}

// One line is a u8 segment count, then segments of rgb + flags (4 bytes) and a string16.
// A helper keeps `return` out of nested loops, which #5399 found Aeneas cannot translate.
fn size_line(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let segment_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut segment = 0;
    while segment < segment_count {
        match cursor.skip(4) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        match cursor.read_u16() {
            Ok(len) => match cursor.skip(len as usize) {
                Ok(()) => {}
                Err(e) => return Err(e),
            },
            Err(e) => return Err(e),
        }
        segment += 1;
    }
    Ok(())
}
