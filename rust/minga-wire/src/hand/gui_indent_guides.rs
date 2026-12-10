//! `gui_indent_guides` (0x91, framing `len16`).
//!
//! One window's indent guides: `window_id(u16) + tab_width(u8) + active_guide_col(u16) + guide_count(u8) + guide_cols(u16 each)`, then optionally `line_count(u16) + indent_levels(u8 each)` (docs/GUI_PROTOCOL.md, 0x91). The levels are optional for backward compatibility: when the payload ends after the guide columns, `indent_levels` is `None` and the frontend draws full-height guides.

use crate::codec::{Cursor, ErrorKind};

/// One decoded `gui_indent_guides` command.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GuiIndentGuides {
    pub window_id: u16,
    /// The tab width the guides were computed with.
    pub tab_width: u8,
    /// The column of the guide that holds the cursor, 0xFFFF for none.
    pub active_guide_col: u16,
    /// Guide columns, counted from the start of the content.
    pub guide_cols: Vec<u16>,
    /// The indent level of each visible line, or `None` when the payload ends after the guide columns.
    pub indent_levels: Option<Vec<u8>>,
}

/// Decodes the body of one `gui_indent_guides` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<GuiIndentGuides, ErrorKind> {
    let window_id = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let tab_width = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let active_guide_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let guide_cols = match read_guide_cols(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let indent_levels = match read_indent_levels(cursor) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(GuiIndentGuides {
        window_id,
        tab_width,
        active_guide_col,
        guide_cols,
        indent_levels,
    })
}

fn read_guide_cols(cursor: &mut Cursor<'_>) -> Result<Vec<u16>, ErrorKind> {
    let guide_count = match cursor.read_u8() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if guide_count > cursor.remaining() / 2 {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut guide_cols = Vec::with_capacity(guide_count);
    let mut index = 0;
    while index < guide_count {
        match cursor.read_u16() {
            Ok(v) => guide_cols.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(guide_cols)
}

/// The optional line levels after the guide columns, `None` when the payload ends first.
fn read_indent_levels(cursor: &mut Cursor<'_>) -> Result<Option<Vec<u8>>, ErrorKind> {
    if cursor.is_at_end() {
        return Ok(None);
    }
    let line_count = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if line_count > cursor.remaining() {
        return Err(ErrorKind::CountExceedsWindow);
    }
    match cursor.read_bytes(line_count) {
        Ok(v) => Ok(Some(v)),
        Err(e) => Err(e),
    }
}

/// The decoded command as the golden fixtures key it, with `IndentLevels` only when the payload carries them.
#[cfg(test)]
pub fn golden(value: &GuiIndentGuides) -> crate::generated::golden::GoldenValue {
    use crate::generated::golden::GoldenValue;
    let mut fields = vec![
        ("WindowID", GoldenValue::Int(u64::from(value.window_id))),
        ("TabWidth", GoldenValue::Int(u64::from(value.tab_width))),
        (
            "ActiveGuideCol",
            GoldenValue::Int(u64::from(value.active_guide_col)),
        ),
        (
            "GuideCols",
            GoldenValue::List(
                value
                    .guide_cols
                    .iter()
                    .map(|c| GoldenValue::Int(u64::from(*c)))
                    .collect(),
            ),
        ),
    ];
    if let Some(levels) = &value.indent_levels {
        fields.push((
            "IndentLevels",
            GoldenValue::List(
                levels
                    .iter()
                    .map(|l| GoldenValue::Int(u64::from(*l)))
                    .collect(),
            ),
        ));
    }
    GoldenValue::Map(fields)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_guide_count_past_the_payload_is_refused_before_reading() {
        // window 1, tab 4, active 0xFFFF, 200 guides but two bytes left.
        let bytes = [0, 1, 4, 0xFF, 0xFF, 200, 0, 1];
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }

    #[test]
    fn a_line_count_past_the_payload_is_refused() {
        let bytes = [0, 1, 4, 0xFF, 0xFF, 0, 0, 9, 1];
        assert_eq!(
            decode(&mut Cursor::new(&bytes)),
            Err(ErrorKind::CountExceedsWindow)
        );
    }
}
