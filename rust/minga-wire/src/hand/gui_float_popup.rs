//! `gui_float_popup` (0x83, framing `custom`).
//!
//! A centred popup of buffer text, such as `*Help*` (docs/GUI_PROTOCOL.md, 0x83): `visible(u8)`, and when it is 1, `width(u16) + height(u16)` in cells, `title(string16)` and `line_count(u16)` lines of `text(string16)`. `visible` is a tag, so the command decodes to `GuiFloatPopup::Hidden` or `GuiFloatPopup::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_float_popup_prefix` reads.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_float_popup_prefix;
use crate::hand::skip;

/// One decoded `gui_float_popup` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiFloatPopup {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the popup.
    Visible(FloatPopup),
}

/// The visible popup.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FloatPopup {
    /// In cells.
    pub width: u16,
    /// In cells.
    pub height: u16,
    pub title: Vec<u8>,
    /// Plain text lines.
    pub lines: Vec<Vec<u8>>,
}

/// Decodes the body of one `gui_float_popup` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiFloatPopup, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_float_popup_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiFloatPopup::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    match decode_popup(cursor) {
        Ok(popup) => Ok(GuiFloatPopup::Visible(popup)),
        Err(e) => Err(e),
    }
}

fn decode_popup(cursor: &mut Cursor<'_>) -> Result<FloatPopup, ErrorKind> {
    let width = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let height = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let title = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let lines = match read_lines(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(FloatPopup {
        width,
        height,
        title,
        lines,
    })
}

fn read_lines(cursor: &mut Cursor<'_>) -> Result<Vec<Vec<u8>>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A line is at least its length(2).
    if count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut lines = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match cursor.read_string16() {
            Ok(v) => lines.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(lines)
}

/// Moves `cursor` from just after the opcode to the end of one `gui_float_popup` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    // width(2) + height(2), then the title.
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match skip::string16(cursor) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip::string16(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

/// The decoded command as the golden fixtures key it: `Visible`, then the popup only when visible.
#[cfg(test)]
pub fn golden(value: &GuiFloatPopup) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let popup = match value {
        GuiFloatPopup::Hidden => return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]),
        GuiFloatPopup::Visible(popup) => popup,
    };
    GoldenValue::Map(vec![
        ("Visible", GoldenValue::Int(1)),
        ("Width", GoldenValue::Int(u64::from(popup.width))),
        ("Height", GoldenValue::Int(u64::from(popup.height))),
        ("Title", GoldenValue::Bytes(popup.title.clone())),
        (
            "Lines",
            GoldenValue::List(
                popup
                    .lines
                    .iter()
                    .map(|l| GoldenValue::Bytes(l.clone()))
                    .collect(),
            ),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_stops_where_size_does() {
        // Visible, 80 by 24, title `T`, two lines `a` and ``, then the next command's opcode.
        let bytes = [1, 0, 80, 0, 24, 0, 1, b'T', 0, 2, 0, 1, b'a', 0, 0, 0x83];
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        assert_eq!(
            value,
            GuiFloatPopup::Visible(FloatPopup {
                width: 80,
                height: 24,
                title: b"T".to_vec(),
                lines: vec![b"a".to_vec(), Vec::new()],
            })
        );
    }

    #[test]
    fn an_unknown_visible_byte_and_a_count_past_the_bytes_left_are_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
        assert_eq!(
            decode(&mut Cursor::new(&[1, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
