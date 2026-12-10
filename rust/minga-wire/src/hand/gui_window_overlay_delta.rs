//! `gui_window_overlay_delta` (0xA0, framing `custom`).
//!
//! A retained window's cursor, cursorline and hover source (docs/GUI_PROTOCOL.md, 0xA0): `window_id(u16) + content_epoch(u32) + flags(u8) + cursor_row(u16) + cursor_col(u16) + cursor_shape(u8)`, then `local_row(u16) + bg(rgb)` when flags bit 1 is set, the mandatory `accessibility_cursor_utf16(u32)`, and the `0x06` document-highlight section payload when flags bit 2 is set. `flags` is kept as sent; the two optional parts are `Some` exactly when their bit is.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_window_content_document_highlights;
use crate::generated::messages::DocumentHighlight;

/// Flags bit 0: the cursor is visible.
pub const CURSOR_VISIBLE: u8 = 0x01;
/// Flags bit 1: a cursorline follows the cursor shape.
pub const CURSORLINE_PRESENT: u8 = 0x02;
/// Flags bit 2: hover source ranges follow the accessibility cursor.
pub const HOVER_SOURCE_PRESENT: u8 = 0x04;

/// One decoded `gui_window_overlay_delta` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiWindowOverlayDelta {
    pub window_id: u16,
    /// The `gui_window_content` epoch this delta applies to.
    pub content_epoch: u32,
    /// `CURSOR_VISIBLE`, `CURSORLINE_PRESENT` and `HOVER_SOURCE_PRESENT`.
    pub flags: u8,
    pub cursor_row: u16,
    pub cursor_col: u16,
    pub cursor_shape: CursorShape,
    /// Present when flags bit 1 is set.
    pub cursorline: Option<OverlayCursorline>,
    /// The row-local UTF-16 cursor offset, 0xFFFFFFFF for no accessible cursor.
    pub accessibility_cursor_utf16: u32,
    /// The resident window's hover ranges, present when flags bit 2 is set; absent clears them.
    pub hover_source: Option<Vec<DocumentHighlight>>,
}

/// `cursor_shape`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CursorShape {
    /// 0.
    #[default]
    Block,
    /// 1.
    Beam,
    /// 2.
    Underline,
}

impl CursorShape {
    /// The shape a wire byte names, or `None` outside the vocabulary.
    pub fn from_wire(byte: u8) -> Option<CursorShape> {
        match byte {
            0 => Some(CursorShape::Block),
            1 => Some(CursorShape::Beam),
            2 => Some(CursorShape::Underline),
            _ => None,
        }
    }

    /// The byte the wire carries.
    pub fn to_wire(self) -> u8 {
        match self {
            CursorShape::Block => 0,
            CursorShape::Beam => 1,
            CursorShape::Underline => 2,
        }
    }
}

/// The cursorline of an overlay delta.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct OverlayCursorline {
    /// The row inside the window.
    pub row: u16,
    /// 0xRRGGBB.
    pub bg: u32,
}

/// Decodes the body of one `gui_window_overlay_delta` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiWindowOverlayDelta, ErrorKind> {
    let window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let content_epoch = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_row = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let cursor_shape = match cursor.read_u8() {
        Ok(v) => match CursorShape::from_wire(v) {
            Some(shape) => shape,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let cursorline = if flags & CURSORLINE_PRESENT != 0 {
        let row = match cursor.read_u16() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        let bg = match cursor.read_u24() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        Some(OverlayCursorline { row, bg })
    } else {
        None
    };
    let accessibility_cursor_utf16 = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let hover_source = if flags & HOVER_SOURCE_PRESENT != 0 {
        match decode_gui_window_content_document_highlights(cursor) {
            Ok(v) => Some(v),
            Err(e) => return Err(e),
        }
    } else {
        None
    };
    Ok(GuiWindowOverlayDelta {
        window_id,
        content_epoch,
        flags,
        cursor_row,
        cursor_col,
        cursor_shape,
        cursorline,
        accessibility_cursor_utf16,
        hover_source,
    })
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
        match decode_gui_window_content_document_highlights(cursor) {
            Ok(_) => {}
            Err(e) => return Err(e),
        }
    }
    Ok(())
}

/// The decoded command as the golden fixtures key it, with the cursorline and hover source only when their flag bits carry them.
#[cfg(test)]
pub fn golden(value: &GuiWindowOverlayDelta) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::{GoldenValue, golden_document_highlight};
    let mut fields = vec![
        ("WindowID", GoldenValue::Int(u64::from(value.window_id))),
        (
            "ContentEpoch",
            GoldenValue::Int(u64::from(value.content_epoch)),
        ),
        ("Flags", GoldenValue::Int(u64::from(value.flags))),
        ("CursorRow", GoldenValue::Int(u64::from(value.cursor_row))),
        ("CursorCol", GoldenValue::Int(u64::from(value.cursor_col))),
        (
            "CursorShape",
            GoldenValue::Int(u64::from(value.cursor_shape.to_wire())),
        ),
    ];
    if let Some(line) = &value.cursorline {
        fields.push(("CursorlineRow", GoldenValue::Int(u64::from(line.row))));
        fields.push(("CursorlineBG", GoldenValue::Int(u64::from(line.bg))));
    }
    fields.push((
        "AccessibilityCursorUtf16",
        GoldenValue::Int(u64::from(value.accessibility_cursor_utf16)),
    ));
    if let Some(ranges) = &value.hover_source {
        fields.push((
            "HoverSource",
            GoldenValue::List(ranges.iter().map(golden_document_highlight).collect()),
        ));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_cursor_shape_outside_its_vocabulary_is_refused_where_it_is() {
        let bytes = [0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0xFF, 0xFF, 0xFF, 0xFF];
        let mut cursor = Cursor::new(&bytes);
        assert_eq!(decode(&mut cursor), Err(ErrorKind::UnknownEnumValue));
        assert_eq!(cursor.pos, 11);
    }

    #[test]
    fn decode_stops_where_size_does_with_every_part_present() {
        let mut bytes = vec![
            0, 3, 0, 0, 0, 9, 0x07, 0, 1, 0, 2, 1, 0, 4, 0x2C, 0x31, 0x3A,
        ];
        bytes.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF]);
        // One hover range: start_row, start_col, end_row, end_col (u16 each) and kind.
        bytes.extend_from_slice(&[0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 4]);
        bytes.push(0xA0);
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        assert_eq!(
            value.cursorline,
            Some(OverlayCursorline {
                row: 4,
                bg: 0x2C313A
            })
        );
        assert_eq!(value.hover_source.map(|r| r.len()), Some(1));
    }
}
