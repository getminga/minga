//! `gui_split_separators` (0x84, framing `custom`).
//!
//! The lines between split panes: `border_color(rgb) + vertical_count(u8)` verticals of `col + start_row + end_row` (u16 each), then `horizontal_count(u8)` horizontals of `row + col + width` (u16 each) (docs/GUI_PROTOCOL.md, 0x84).
//!
//! Its `command_fields` entry is marked `prefix = true`: it describes the colour and the vertical count, and `generated::decode::decode_gui_split_separators_prefix` reads them.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::decode_gui_split_separators_prefix;

/// One decoded `gui_split_separators` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiSplitSeparators {
    /// The separator colour, 0xRRGGBB.
    pub bg: u32,
    pub verticals: Vec<VerticalSeparator>,
    pub horizontals: Vec<HorizontalSeparator>,
}

/// A vertical line at `col` from `start_row` to `end_row`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct VerticalSeparator {
    pub col: u16,
    pub start_row: u16,
    pub end_row: u16,
}

/// A horizontal line on `row` from `col`, `width` cells long.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HorizontalSeparator {
    pub row: u16,
    pub col: u16,
    pub width: u16,
}

/// Decodes the body of one `gui_split_separators` command. `cursor` starts after the opcode and its bytes run to the end of the packet; the decoder leaves `cursor.pos` where the command ends.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiSplitSeparators, ErrorKind> {
    let prefix = match decode_gui_split_separators_prefix(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let verticals = match read_verticals(cursor, prefix.vertical_count as usize) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let horizontals = match read_horizontals(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiSplitSeparators {
        bg: prefix.bg,
        verticals,
        horizontals,
    })
}

/// Reads `vertical_count` verticals, after checking the bytes left could hold them.
fn read_verticals(
    cursor: &mut Cursor<'_>,
    vertical_count: usize,
) -> Result<Vec<VerticalSeparator>, ErrorKind> {
    if vertical_count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut verticals = Vec::with_capacity(vertical_count);
    let mut index = 0;
    while index < vertical_count {
        match read_three(cursor) {
            Ok((col, start_row, end_row)) => verticals.push(VerticalSeparator {
                col,
                start_row,
                end_row,
            }),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(verticals)
}

/// Reads the horizontal count and that many horizontals.
fn read_horizontals(cursor: &mut Cursor<'_>) -> Result<Vec<HorizontalSeparator>, ErrorKind> {
    let horizontal_count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if horizontal_count > cursor.remaining() / 6 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut horizontals = Vec::with_capacity(horizontal_count);
    let mut index = 0;
    while index < horizontal_count {
        match read_three(cursor) {
            Ok((row, col, width)) => horizontals.push(HorizontalSeparator { row, col, width }),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(horizontals)
}

// Both separator kinds are three u16s.
fn read_three(cursor: &mut Cursor<'_>) -> Result<(u16, u16, u16), ErrorKind> {
    let a = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let b = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let c = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok((a, b, c))
}

/// Moves `cursor` from just after the opcode to the end of one `gui_split_separators` command, so a packet can be split without decoding it.
pub fn size(cursor: &mut Cursor<'_>) -> Result<(), ErrorKind> {
    // GUI_PROTOCOL.md: border rgb, vertical_count:u8 and verticals of 6 bytes, horizontal_count:u8 and horizontals of 6 bytes.
    match cursor.skip(3) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let verticals = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match cursor.skip(verticals as usize * 6) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let horizontals = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    cursor.skip(horizontals as usize * 6)
}

/// The decoded command as the golden fixtures key it.
#[cfg(test)]
pub fn golden(value: &GuiSplitSeparators) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let int = |v: u16| GoldenValue::Int(u64::from(v));
    GoldenValue::Map(vec![
        ("BG", GoldenValue::Int(u64::from(value.bg))),
        (
            "Verticals",
            GoldenValue::List(
                value
                    .verticals
                    .iter()
                    .map(|v| {
                        GoldenValue::Map(vec![
                            ("Col", int(v.col)),
                            ("StartRow", int(v.start_row)),
                            ("EndRow", int(v.end_row)),
                        ])
                    })
                    .collect(),
            ),
        ),
        (
            "Horizontals",
            GoldenValue::List(
                value
                    .horizontals
                    .iter()
                    .map(|h| {
                        GoldenValue::Map(vec![
                            ("Row", int(h.row)),
                            ("Col", int(h.col)),
                            ("Width", int(h.width)),
                        ])
                    })
                    .collect(),
            ),
        ),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_vertical_count_past_the_packet_is_refused() {
        assert_eq!(
            decode(&mut Cursor::new(&[0, 0, 0, 3, 0, 1, 0, 2, 0, 3, 0])),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
