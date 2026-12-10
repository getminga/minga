//! `gui_picker_preview` (0x7D, framing `custom`).
//!
//! The preview of the selected picker item (docs/GUI_PROTOCOL.md, 0x7D): `visible(u8)`, and when it is 1, `line_count(u16)` lines of `segment_count(u8)` segments of `fg(rgb) + flags(u8, bit 0 bold) + text(string16)`. The command is not sectioned. `visible` is a tag, so it decodes to `GuiPickerPreview::Hidden` or `GuiPickerPreview::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_picker_preview_prefix` reads.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_picker_preview_prefix;

/// One decoded `gui_picker_preview` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiPickerPreview {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the preview's lines, which may be none.
    Visible(Vec<PreviewLine>),
}

/// One preview line.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PreviewLine {
    pub segments: Vec<PreviewSegment>,
}

/// One styled run of text.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PreviewSegment {
    /// 0xRRGGBB.
    pub fg: u32,
    /// Bit 0 bold.
    pub flags: u8,
    pub text: Vec<u8>,
}

/// Decodes the body of one `gui_picker_preview` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiPickerPreview, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_picker_preview_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiPickerPreview::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    let line_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A line is at least its segment count.
    if line_count > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut lines = Vec::with_capacity(line_count);
    let mut index = 0;
    while index < line_count {
        match decode_line(cursor) {
            Ok(v) => lines.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(GuiPickerPreview::Visible(lines))
}

// A helper keeps `return` out of nested loops, which #5399 found Aeneas cannot translate.
fn decode_line(cursor: &mut Cursor<'_>) -> Result<PreviewLine, ErrorKind> {
    let segment_count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A segment is at least fg(3) + flags(1) + text_len(2).
    if segment_count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut segments = Vec::with_capacity(segment_count);
    let mut index = 0;
    while index < segment_count {
        match decode_segment(cursor) {
            Ok(v) => segments.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(PreviewLine { segments })
}

fn decode_segment(cursor: &mut Cursor<'_>) -> Result<PreviewSegment, ErrorKind> {
    let fg = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(PreviewSegment { fg, flags, text })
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
        match skip_segment(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        segment += 1;
    }
    Ok(())
}

/// Moves past one segment: rgb + flags (4 bytes), then a string16.
fn skip_segment(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    match cursor.skip(4) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}

/// The decoded command as the golden fixtures key it: `Visible`, then `Lines` only when visible.
#[cfg(test)]
pub fn golden(value: &GuiPickerPreview) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let lines = match value {
        GuiPickerPreview::Hidden => {
            return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]);
        }
        GuiPickerPreview::Visible(lines) => lines,
    };
    let segment = |s: &PreviewSegment| {
        GoldenValue::Map(vec![
            ("FG", GoldenValue::Int(u64::from(s.fg))),
            ("Flags", GoldenValue::Int(u64::from(s.flags))),
            ("Text", GoldenValue::Bytes(s.text.clone())),
        ])
    };
    let line = |l: &PreviewLine| {
        GoldenValue::Map(vec![(
            "Segments",
            GoldenValue::List(l.segments.iter().map(segment).collect()),
        )])
    };
    GoldenValue::Map(vec![
        ("Visible", GoldenValue::Int(1)),
        ("Lines", GoldenValue::List(lines.iter().map(line).collect())),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_stops_where_size_does() {
        // Visible, one line of one segment, then the next command's opcode.
        let bytes = [1, 0, 1, 1, 0xAA, 0xBB, 0xCC, 1, 0, 2, b'h', b'i', 0x7D];
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded);
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(
            value,
            Ok(GuiPickerPreview::Visible(vec![PreviewLine {
                segments: vec![PreviewSegment {
                    fg: 0xAABBCC,
                    flags: 1,
                    text: b"hi".to_vec(),
                }],
            }]))
        );
    }

    #[test]
    fn a_visible_byte_other_than_zero_or_one_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
    }
}
