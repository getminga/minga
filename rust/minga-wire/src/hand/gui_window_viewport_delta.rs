//! `gui_window_viewport_delta` (0xA1, framing `sectioned32`).
//!
//! The schema describes its sections, but its rows are read through one buffer per row section (#5398, `window_rows`), so the opcode is decoded by hand with `gui_window_content` and `gui_window_rows_delta`. Its row section is a complete snapshot of tagged entries: a ref (`row_id + content_hash`) to a row the frontend holds, or a full row. The schema describes those entries as plain rows; the wire and `docs/GUI_PROTOCOL.md` ("0xA1 - gui_window_viewport_delta and 0xA2 - gui_window_rows_delta") tag them, and this decoder follows the wire.

use crate::codec::{Cursor, ErrorKind};
use crate::framing;
use crate::generated::decode::decode_gui_window_viewport_delta_header;
use crate::generated::messages::GuiWindowViewportDeltaHeader;
use crate::hand::window_rows::{
    RowEntryList, WindowSections, decode_row_entry_list, decode_window_section,
};

/// One decoded `gui_window_viewport_delta` command. Each section is `None` when the command does not carry it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowViewportDelta {
    pub header: Option<GuiWindowViewportDeltaHeader>,
    pub rows: Option<RowEntryList>,
    pub sections: WindowSections,
}

/// Decodes the body of one `gui_window_viewport_delta` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiWindowViewportDelta, ErrorKind> {
    let section_count = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut message = GuiWindowViewportDelta::default();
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
    message: &mut GuiWindowViewportDelta,
) -> Result<(), ErrorKind> {
    let (id, mut section) = match framing::next_section(cursor, true) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end = section.bytes.len();
    let outcome = match id {
        0x01 => match decode_gui_window_viewport_delta_header(&mut section) {
            Ok(v) => {
                message.header = Some(v);
                Ok(())
            }
            Err(e) => Err(e),
        },
        0x02 => match decode_row_entry_list(&mut section) {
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
impl GuiWindowViewportDelta {
    /// The golden value of this command, keyed as `beam_to_frontend.json` writes it.
    pub(crate) fn golden_value(&self) -> crate::generated::golden::GoldenValue {
        use crate::generated::encode::encode_gui_window_viewport_delta_header;
        use crate::hand::window_rows::golden;

        let mut fields = Vec::new();
        if let Some(v) = &self.header {
            fields.push((
                "Header",
                golden::via_generated(
                    "GuiWindowViewportDeltaHeader",
                    v,
                    encode_gui_window_viewport_delta_header,
                ),
            ));
        }
        if let Some(v) = &self.rows {
            fields.push(("Rows", golden::row_entry_list(v)));
        }
        golden::window_sections(&self.sections, &mut fields);
        crate::generated::golden::GoldenValue::Map(fields)
    }
}
