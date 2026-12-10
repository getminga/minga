//! `gui_window_content` (0x80, framing `len32`).
//!
//! The schema describes its sections, but its rows are read through one buffer per row section (#5398, `window_rows`), so the opcode is decoded by hand. The body is `section_count(1)`, then sections of `section_id(1) + section_len(4) + payload` (`docs/GUI_PROTOCOL.md`, "0x80 — gui_window_content").

use crate::codec::{Cursor, ErrorKind};
use crate::framing;
use crate::generated::decode::decode_gui_window_content_header;
use crate::generated::messages::GuiWindowContentHeader;
use crate::hand::window_rows::{RowList, WindowSections, decode_row_list, decode_window_section};

/// One decoded `gui_window_content` command. Each section is `None` when the command does not carry it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowContent {
    pub header: Option<GuiWindowContentHeader>,
    pub rows: Option<RowList>,
    pub sections: WindowSections,
}

/// Decodes the body of one `gui_window_content` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiWindowContent, ErrorKind> {
    let section_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut message = GuiWindowContent::default();
    let mut index = 0;
    while index < section_count {
        match decode_section(cursor, &mut message) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(message)
}

/// Reads one section into `message`. On an error `cursor.pos` is where the section's decoder stopped.
fn decode_section(
    cursor: &mut Cursor<'_>,
    message: &mut GuiWindowContent,
) -> Result<(), ErrorKind> {
    let (id, mut section) = match framing::next_section(cursor, true) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end = section.bytes.len();
    let outcome = match id {
        0x01 => match decode_gui_window_content_header(&mut section) {
            Ok(v) => {
                message.header = Some(v);
                Ok(())
            }
            Err(e) => Err(e),
        },
        0x02 => match decode_row_list(&mut section) {
            Ok(v) => {
                message.rows = Some(v);
                Ok(())
            }
            Err(e) => Err(e),
        },
        _ => decode_window_section(id, &mut section, &mut message.sections),
    };
    match outcome {
        Ok(()) => {}
        Err(e) => {
            cursor.pos = section.pos;
            return Err(e);
        }
    }
    if section.pos != end {
        cursor.pos = section.pos;
        return Err(ErrorKind::TrailingBytes);
    }
    Ok(())
}

#[cfg(test)]
impl GuiWindowContent {
    /// The golden value of this command, keyed as `beam_to_frontend.json` writes it.
    pub(crate) fn golden_value(&self) -> crate::generated::golden::GoldenValue {
        use crate::generated::encode::encode_gui_window_content_header;
        use crate::hand::window_rows::golden;

        let mut fields = Vec::new();
        if let Some(v) = &self.header {
            fields.push((
                "Header",
                golden::via_generated(
                    "GuiWindowContentHeader",
                    v,
                    encode_gui_window_content_header,
                ),
            ));
        }
        if let Some(v) = &self.rows {
            fields.push(("Rows", golden::row_list(v)));
        }
        golden::window_sections(&self.sections, &mut fields);
        crate::generated::golden::GoldenValue::Map(fields)
    }
}
