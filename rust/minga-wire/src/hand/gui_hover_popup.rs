//! `gui_hover_popup` (0x81, framing `custom`).
//!
//! The LSP hover popup (docs/GUI_PROTOCOL.md, 0x81): `visible(u8)`, and when it is 1, `anchor_row(u16) + anchor_col(u16) + focused(u8) + scroll_offset(u16)` and the content as `line_count(u16)` styled lines, the layout `rich_lines` reads. A segment's layout depends on its style byte, so a segment decodes to a `rich_lines::SegmentStyle` variant. `visible` is a tag, so the command decodes to `GuiHoverPopup::Hidden` or `GuiHoverPopup::Visible`.
//!
//! Its `command_fields` entry is marked `prefix = true` and describes `visible`, which `generated::decode::decode_gui_hover_popup_prefix` reads. The BEAM sends a `gui_hover_action` after every visible popup as its own command.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_hover_popup_prefix;
use crate::hand::rich_lines::{self, Line};

/// One decoded `gui_hover_popup` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum GuiHoverPopup {
    /// `visible` 0: nothing follows.
    #[default]
    Hidden,
    /// `visible` 1: the popup.
    Visible(HoverPopup),
}

/// The visible hover popup, placed at its anchor token.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HoverPopup {
    pub anchor_row: u16,
    pub anchor_col: u16,
    /// 1 when the popup has focus: its border uses the accent colour and it scrolls.
    pub focused: u8,
    pub scroll_offset: u16,
    pub lines: Vec<Line>,
}

/// Decodes the body of one `gui_hover_popup` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiHoverPopup, ErrorKind> {
    let start = cursor.pos;
    let prefix = match decode_gui_hover_popup_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match prefix.visible {
        0 => return Ok(GuiHoverPopup::Hidden),
        1 => {}
        _ => {
            cursor.pos = start;
            return Err(ErrorKind::UnknownEnumValue);
        }
    }
    match decode_popup(cursor) {
        Ok(popup) => Ok(GuiHoverPopup::Visible(popup)),
        Err(e) => Err(e),
    }
}

fn decode_popup(cursor: &mut Cursor<'_>) -> Result<HoverPopup, ErrorKind> {
    let anchor_row = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let anchor_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let focused = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let scroll_offset = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let lines = match rich_lines::read_lines(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(HoverPopup {
        anchor_row,
        anchor_col,
        focused,
        scroll_offset,
        lines,
    })
}

/// Moves `cursor` from just after the opcode to the end of one `gui_hover_popup` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let visible = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if visible == 0 {
        return Ok(());
    }
    // anchor_row(2) + anchor_col(2) + focused(1) + scroll_offset(2), then the lines.
    match cursor.skip(7) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    rich_lines::skip_lines(cursor)
}

/// The decoded command as the golden fixtures key it: `Visible`, then the popup only when visible. A segment carries `FG` and `Flags` for style 13 and `LinkID` for styles 14 and 15.
#[cfg(test)]
pub fn golden(value: &GuiHoverPopup) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    use crate::hand::rich_lines::{LineType, Segment, SegmentStyle};
    let popup = match value {
        GuiHoverPopup::Hidden => return GoldenValue::Map(vec![("Visible", GoldenValue::Int(0))]),
        GuiHoverPopup::Visible(popup) => popup,
    };
    let int = |v: u64| GoldenValue::Int(v);
    let segment = |s: &Segment| {
        let text = ("Text", GoldenValue::Bytes(s.text.clone()));
        let plain = |style: u64| GoldenValue::Map(vec![("Style", int(style)), text.clone()]);
        match s.style {
            SegmentStyle::Plain => plain(0),
            SegmentStyle::Bold => plain(1),
            SegmentStyle::Italic => plain(2),
            SegmentStyle::BoldItalic => plain(3),
            SegmentStyle::Code => plain(4),
            SegmentStyle::CodeBlock => plain(5),
            SegmentStyle::CodeContent => plain(6),
            SegmentStyle::Header1 => plain(7),
            SegmentStyle::Header2 => plain(8),
            SegmentStyle::Header3 => plain(9),
            SegmentStyle::Blockquote => plain(10),
            SegmentStyle::ListBullet => plain(11),
            SegmentStyle::Rule => plain(12),
            SegmentStyle::Syntax {
                rgb,
                bold,
                italic,
                underline,
            } => GoldenValue::Map(vec![
                ("Style", int(13)),
                ("FG", int(u64::from(rgb))),
                (
                    "Flags",
                    int(u64::from(bold) | u64::from(italic) << 1 | u64::from(underline) << 2),
                ),
                text.clone(),
            ]),
            SegmentStyle::Link { link_id, selected } => GoldenValue::Map(vec![
                ("Style", int(if selected { 15 } else { 14 })),
                ("LinkID", int(u64::from(link_id))),
                text.clone(),
            ]),
        }
    };
    let line_type = |t: LineType| match t {
        LineType::Text => 0,
        LineType::Code => 1,
        LineType::CodeHeader => 2,
        LineType::Header => 3,
        LineType::Blockquote => 4,
        LineType::ListItem => 5,
        LineType::Rule => 6,
        LineType::Empty => 7,
    };
    let line = |l: &Line| {
        GoldenValue::Map(vec![
            ("LineType", int(line_type(l.line_type))),
            (
                "Segments",
                GoldenValue::List(l.segments.iter().map(segment).collect()),
            ),
        ])
    };
    GoldenValue::Map(vec![
        ("Visible", int(1)),
        ("AnchorRow", int(u64::from(popup.anchor_row))),
        ("AnchorCol", int(u64::from(popup.anchor_col))),
        ("Focused", int(u64::from(popup.focused))),
        ("ScrollOffset", int(u64::from(popup.scroll_offset))),
        (
            "Lines",
            GoldenValue::List(popup.lines.iter().map(line).collect()),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hand::rich_lines::{LineType, Segment, SegmentStyle};

    /// A visible popup with one code line of a syntax run and a link, then the next command's opcode.
    fn one_line() -> Vec<u8> {
        let mut b = vec![1, 0, 2, 0, 3, 0, 0, 0, 0, 1, 1, 0, 2];
        b.extend_from_slice(&[13, 0xAA, 0xBB, 0xCC, 0b011, 0, 1, b'f']);
        b.extend_from_slice(&[15, 0, 7, 0, 1, b'd']);
        b.push(0x96);
        b
    }

    #[test]
    fn decode_stops_where_size_does() {
        let bytes = one_line();
        let mut decoded = Cursor::new(&bytes);
        let value = decode(&mut decoded).expect("decodes");
        let mut sized = Cursor::new(&bytes);
        assert_eq!(size(&mut sized), Ok(()));
        assert_eq!(decoded.pos, sized.pos);
        assert_eq!(decoded.pos, bytes.len() - 1);
        assert_eq!(
            value,
            GuiHoverPopup::Visible(HoverPopup {
                anchor_row: 2,
                anchor_col: 3,
                focused: 0,
                scroll_offset: 0,
                lines: vec![Line {
                    line_type: LineType::Code,
                    segments: vec![
                        Segment {
                            style: SegmentStyle::Syntax {
                                rgb: 0xAABBCC,
                                bold: true,
                                italic: true,
                                underline: false,
                            },
                            text: b"f".to_vec(),
                        },
                        Segment {
                            style: SegmentStyle::Link {
                                link_id: 7,
                                selected: true,
                            },
                            text: b"d".to_vec(),
                        },
                    ],
                }],
            })
        );
    }

    #[test]
    fn a_visible_byte_or_segment_style_outside_the_vocabulary_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[2])),
            Err(ErrorKind::UnknownEnumValue)
        );
        let mut bytes = one_line();
        // The first segment's style.
        bytes[13] = 16;
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::UnknownEnumValue)
        );
    }
}
