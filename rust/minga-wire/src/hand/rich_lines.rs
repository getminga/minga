//! Styled documentation lines, the layout `gui_completion_selection` (0xA6) carries in its `documentation` field and `gui_hover_popup` (0x81) uses for its content (docs/GUI_PROTOCOL.md, 0xA6; `Minga.Frontend.Adapter.GUI.RichLineEncoder` writes it).
//!
//! The field is `line_count(u16)` and then the lines, each `line_type(u8) + segment_count(u16) + segments`. A segment starts with `style(u8)`: style 13 adds `rgb(u24) + flags(u8)` before the text, styles 14 and 15 add `link_id(u16)`, and the text is always a `string16`. An empty field means there are no lines. This is not an opcode, so it has no `decode` of its own: `decode_lines` takes the field's bytes, which `gui_completion_selection::decode` returns as they were sent, and `read_lines` and `skip_lines` read the same layout in place for `gui_hover_popup`.

use crate::codec::{Cursor, ErrorKind};

/// What kind of line this is.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LineType {
    #[default]
    Text,
    Code,
    CodeHeader,
    Header,
    Blockquote,
    ListItem,
    Rule,
    Empty,
}

impl LineType {
    /// The line type a wire byte names, or `None` for a byte the protocol does not define.
    pub fn from_wire(byte: u8) -> Option<LineType> {
        match byte {
            0 => Some(LineType::Text),
            1 => Some(LineType::Code),
            2 => Some(LineType::CodeHeader),
            3 => Some(LineType::Header),
            4 => Some(LineType::Blockquote),
            5 => Some(LineType::ListItem),
            6 => Some(LineType::Rule),
            7 => Some(LineType::Empty),
            _ => None,
        }
    }
}

/// How one segment of text is drawn.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum SegmentStyle {
    #[default]
    Plain,
    Bold,
    Italic,
    BoldItalic,
    Code,
    CodeBlock,
    CodeContent,
    Header1,
    Header2,
    Header3,
    Blockquote,
    ListBullet,
    Rule,
    /// Style 13: a syntax-highlighted run, with its colour and the flags that were set.
    Syntax {
        rgb: u32,
        bold: bool,
        italic: bool,
        underline: bool,
    },
    /// Style 14, or style 15 when `selected` is true: a documentation link.
    Link {
        link_id: u16,
        selected: bool,
    },
}

/// One styled run of text. The text is the UTF-8 bytes as sent; checking them is the model's job.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Segment {
    pub style: SegmentStyle,
    pub text: Vec<u8>,
}

/// One line of documentation or hover content.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Line {
    pub line_type: LineType,
    pub segments: Vec<Segment>,
}

/// Decodes a `documentation` field's bytes into lines. Empty bytes give no lines. A count the bytes cannot hold, bytes cut short, bytes left over, and an unknown line type or style are errors.
pub fn decode_lines(bytes: &[u8]) -> Result<Vec<Line>, ErrorKind> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    let mut cursor = Cursor::new(bytes);
    let lines = match read_lines(&mut cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if !cursor.is_at_end() {
        return Err(ErrorKind::TrailingBytes);
    }
    Ok(lines)
}

/// Reads `line_count(u16)` and the lines from `cursor`, which `gui_hover_popup` carries inline after its header.
pub fn read_lines(cursor: &mut Cursor<'_>) -> Result<Vec<Line>, ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A line is at least line_type(1) + segment_count(2).
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut lines = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_line(cursor) {
            Ok(v) => lines.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(lines)
}

fn read_line(cursor: &mut Cursor<'_>) -> Result<Line, ErrorKind> {
    let line_type = match cursor.read_u8() {
        Ok(v) => match LineType::from_wire(v) {
            Some(value) => value,
            None => {
                cursor.pos -= 1;
                return Err(ErrorKind::UnknownEnumValue);
            }
        },
        Err(e) => return Err(e),
    };
    let count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    // A segment is at least style(1) + text_len(2).
    if count > cursor.remaining() / 3 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut segments = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_segment(cursor) {
            Ok(v) => segments.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(Line {
        line_type,
        segments,
    })
}

fn read_segment(cursor: &mut Cursor<'_>) -> Result<Segment, ErrorKind> {
    let style = match read_style(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text = match cursor.read_string16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(Segment { style, text })
}

fn read_style(cursor: &mut Cursor<'_>) -> Result<SegmentStyle, ErrorKind> {
    let tag = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match tag {
        0 => Ok(SegmentStyle::Plain),
        1 => Ok(SegmentStyle::Bold),
        2 => Ok(SegmentStyle::Italic),
        3 => Ok(SegmentStyle::BoldItalic),
        4 => Ok(SegmentStyle::Code),
        5 => Ok(SegmentStyle::CodeBlock),
        6 => Ok(SegmentStyle::CodeContent),
        7 => Ok(SegmentStyle::Header1),
        8 => Ok(SegmentStyle::Header2),
        9 => Ok(SegmentStyle::Header3),
        10 => Ok(SegmentStyle::Blockquote),
        11 => Ok(SegmentStyle::ListBullet),
        12 => Ok(SegmentStyle::Rule),
        13 => read_syntax(cursor),
        14 => read_link(cursor, false),
        15 => read_link(cursor, true),
        _ => {
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

fn read_syntax(cursor: &mut Cursor<'_>) -> Result<SegmentStyle, ErrorKind> {
    let rgb = match cursor.read_u24() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let flags = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SegmentStyle::Syntax {
        rgb,
        bold: flags & 0x01 != 0,
        italic: flags & 0x02 != 0,
        underline: flags & 0x04 != 0,
    })
}

fn read_link(cursor: &mut Cursor<'_>, selected: bool) -> Result<SegmentStyle, ErrorKind> {
    let link_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(SegmentStyle::Link { link_id, selected })
}

/// Moves `cursor` past `line_count(u16)` and the lines without decoding them, for a custom-framed opcode's `size`.
pub fn skip_lines(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_line(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_line(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // line_type(1), then the segment count.
    match cursor.skip(1) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut index = 0;
    while index < count {
        match skip_segment(cursor) {
            Ok(()) => {}
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(())
}

fn skip_segment(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    let style = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    // Style 13 adds rgb(3) + flags(1), styles 14 and 15 add link_id(2); an unknown style is the decoder's to refuse.
    let extra = match style {
        13 => 4,
        14 | 15 => 2,
        _ => 0,
    };
    match cursor.skip(extra) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    match cursor.read_u16() {
        Ok(len) => cursor.skip(len as usize),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hand::gui_completion_selection;
    use crate::test_support::{Json, base64_decode, parse_json, repo_root};

    /// The documentation bytes of a real BEAM `gui_completion_selection`, read from the golden fixtures.
    fn fixture_documentation(name: &str) -> Vec<u8> {
        let path = repo_root().join("test/fixtures/protocol_golden/beam_to_frontend.json");
        let text = std::fs::read_to_string(&path).expect("read the inbound fixtures");
        let json = parse_json(&text).expect("parse the inbound fixtures");
        for fixture in json.as_array().expect("a list of fixtures") {
            if fixture.get("name").and_then(Json::as_str) == Some(name) {
                let payload = fixture
                    .get("payload")
                    .and_then(Json::as_str)
                    .expect("a payload");
                let bytes = base64_decode(payload).expect("base64");
                // opcode(1) + len16(2), then the body.
                let mut cursor = Cursor::new(&bytes[3..]);
                return gui_completion_selection::decode(&mut cursor)
                    .expect("the fixture decodes")
                    .documentation;
            }
        }
        panic!("no fixture named {name}");
    }

    fn text(style: SegmentStyle, text: &str) -> Segment {
        Segment {
            style,
            text: text.as_bytes().to_vec(),
        }
    }

    /// Two lines: a text line with a syntax run and a plain run, then a code-header line with a selected link and an unselected link.
    fn styled() -> Vec<u8> {
        let mut b = vec![0, 2];
        b.extend_from_slice(&[0, 0, 2]);
        b.extend_from_slice(&[13, 0x12, 0x34, 0x56, 0b101, 0, 2, b'a', b'b']);
        b.extend_from_slice(&[0, 0, 1, b'c']);
        b.extend_from_slice(&[2, 0, 2]);
        b.extend_from_slice(&[15, 0, 7, 0, 1, b'x']);
        b.extend_from_slice(&[14, 1, 0, 0, 1, b'y']);
        b
    }

    #[test]
    fn the_beam_documentation_decodes_to_its_lines() {
        let bytes = fixture_documentation("gui_completion_selection.multibyte_id_with_docs");
        let lines = decode_lines(&bytes).expect("decodes");
        assert_eq!(
            lines,
            vec![
                Line {
                    line_type: LineType::Text,
                    segments: vec![text(SegmentStyle::Plain, "Returns \u{3bb}.")],
                },
                Line {
                    line_type: LineType::Code,
                    segments: vec![text(SegmentStyle::Code, "foo()")],
                },
            ]
        );
    }

    #[test]
    fn syntax_segments_keep_their_colour_and_flags_and_links_keep_their_id_and_selection() {
        let lines = decode_lines(&styled()).expect("decodes");
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].line_type, LineType::Text);
        assert_eq!(
            lines[0].segments,
            vec![
                text(
                    SegmentStyle::Syntax {
                        rgb: 0x123456,
                        bold: true,
                        italic: false,
                        underline: true,
                    },
                    "ab"
                ),
                text(SegmentStyle::Plain, "c"),
            ]
        );
        assert_eq!(lines[1].line_type, LineType::CodeHeader);
        assert_eq!(
            lines[1].segments,
            vec![
                text(
                    SegmentStyle::Link {
                        link_id: 7,
                        selected: true
                    },
                    "x"
                ),
                text(
                    SegmentStyle::Link {
                        link_id: 256,
                        selected: false
                    },
                    "y"
                ),
            ]
        );
    }

    #[test]
    fn an_empty_field_has_no_lines() {
        assert_eq!(decode_lines(&[]), Ok(Vec::new()));
        // A present field with a zero count is also no lines.
        assert_eq!(decode_lines(&[0, 0]), Ok(Vec::new()));
    }

    #[test]
    fn every_prefix_of_a_valid_field_is_an_error_and_never_a_panic() {
        let mut inputs = vec![styled()];
        inputs.push(fixture_documentation(
            "gui_completion_selection.multibyte_id_with_docs",
        ));
        for full in inputs {
            assert!(decode_lines(&full).is_ok());
            // A zero-length prefix is the empty field, which is valid.
            for len in 1..full.len() {
                assert!(
                    decode_lines(&full[..len]).is_err(),
                    "a {len} byte prefix of {} decoded",
                    full.len()
                );
            }
        }
    }

    #[test]
    fn extra_bytes_unknown_line_types_and_unknown_styles_are_errors() {
        let mut trailing = styled();
        trailing.push(0);
        assert_eq!(decode_lines(&trailing), Err(ErrorKind::TrailingBytes));

        // One line of the given type with no segments.
        assert!(decode_lines(&[0, 1, 7, 0, 0]).is_ok());
        assert_eq!(
            decode_lines(&[0, 1, 8, 0, 0]),
            Err(ErrorKind::UnknownEnumValue)
        );

        // One text line with one segment of the given style and an empty text.
        assert!(decode_lines(&[0, 1, 0, 0, 1, 12, 0, 0]).is_ok());
        assert_eq!(
            decode_lines(&[0, 1, 0, 0, 1, 16, 0, 0]),
            Err(ErrorKind::UnknownEnumValue)
        );
    }

    #[test]
    fn a_count_larger_than_the_bytes_left_is_refused_before_anything_is_allocated() {
        assert_eq!(
            decode_lines(&[0xff, 0xff, 0, 0, 0]),
            Err(ErrorKind::CountExceedsWindow)
        );
        assert_eq!(
            decode_lines(&[0, 1, 0, 0xff, 0xff, 0, 0]),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
