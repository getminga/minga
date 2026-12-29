//! The text and caret the widget gives assistive technology, built from the rows it last presented.
//!
//! `docs/GUI_PROTOCOL.md` (0x80 section 0x0C) asks each visible pane for one virtual text area whose value, caret and selection come from the exact presented snapshot, never from a newer committed but unpresented frame. So the widget rebuilds this model when it draws, and GTK's accessible text interface reads it. Offsets are in characters, as GTK's interface counts them; the BEAM's row-local UTF-16 offsets are turned into characters here.

use gtk::AccessibleTextGranularity as Granularity;
use gtk4 as gtk;

use super::columns::{RowColumns, char_offset_of_utf16};
use super::source::INLINE_OBJECT_IMAGE;

/// Spoken accessibility metadata for one presented inline object capsule (#5300).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InlineObjectAccessible {
    pub object_id: u32,
    pub kind: u8,
    pub description: String,
}

/// Builds the screen-reader description for an inline object capsule, matching macOS VoiceOver:
/// uses `accessibility_label` (falling back to `label`) and appends pixel dimensions for images once decoded.
pub fn inline_object_spoken_description(
    accessibility_label: &str,
    fallback_label: &str,
    kind: u8,
    decoded_dimensions: Option<(u32, u32)>,
) -> String {
    let base = if !accessibility_label.is_empty() {
        accessibility_label
    } else {
        fallback_label
    };
    if kind == INLINE_OBJECT_IMAGE
        && let Some((w, h)) = decoded_dimensions
    {
        format!("{base}, {w} by {h} pixels")
    } else {
        base.to_string()
    }
}

/// The presented rows as one text, with the caret and selection in character offsets.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AccessibleModel {
    /// The rows joined by newlines.
    pub text: String,
    /// The character offset where each row starts.
    row_starts: Vec<u32>,
    /// The character count of each row.
    row_chars: Vec<u32>,
    /// The presented row index of the first row in `text`.
    first_row: usize,
    pub caret: u32,
    pub selections: Vec<(u32, u32)>,
    pub label: String,
    pub inline_objects: Vec<InlineObjectAccessible>,
}

impl AccessibleModel {
    /// Builds the model for `rows`, the texts of presented rows from `first_row`.
    pub fn new(first_row: usize, rows: &[String]) -> AccessibleModel {
        let mut model = AccessibleModel {
            first_row,
            ..AccessibleModel::default()
        };
        let mut offset = 0u32;
        for (index, row) in rows.iter().enumerate() {
            if index > 0 {
                model.text.push('\n');
                offset += 1;
            }
            model.text.push_str(row);
            let chars = row.chars().count() as u32;
            model.row_starts.push(offset);
            model.row_chars.push(chars);
            offset += chars;
        }
        model
    }

    /// The character count of the whole text.
    pub fn len(&self) -> u32 {
        self.row_starts
            .last()
            .zip(self.row_chars.last())
            .map_or(0, |(s, c)| s + c)
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    fn row_text(&self, row: usize) -> Option<&str> {
        let local = row.checked_sub(self.first_row)?;
        self.text.split('\n').nth(local)
    }

    /// The character offset of a row-local UTF-16 offset, or `None` for a row outside the text.
    pub fn offset_of_utf16(&self, row: usize, utf16: u32) -> Option<u32> {
        let local = row.checked_sub(self.first_row)?;
        let start = *self.row_starts.get(local)?;
        Some(start + char_offset_of_utf16(self.row_text(row)?, utf16))
    }

    /// The character offset of a display column, for a caret the BEAM gave no UTF-16 offset for.
    pub fn offset_of_col(&self, row: usize, col: u16) -> Option<u32> {
        let local = row.checked_sub(self.first_row)?;
        let start = *self.row_starts.get(local)?;
        let text = self.row_text(row)?;
        let byte = RowColumns::new(text).byte_at_col(u32::from(col), text.len());
        Some(start + text[..byte].chars().count() as u32)
    }

    /// The UTF-8 bytes from character `start` to character `end`.
    pub fn contents(&self, start: u32, end: u32) -> &str {
        let (a, b) = (self.byte_of(start), self.byte_of(end.max(start)));
        &self.text[a..b]
    }

    fn byte_of(&self, chars: u32) -> usize {
        self.text
            .char_indices()
            .nth(chars as usize)
            .map_or(self.text.len(), |(b, _)| b)
    }

    /// The span of `granularity` around character `offset`: its start, end and text.
    pub fn contents_at(&self, offset: u32, granularity: Granularity) -> (u32, u32) {
        let len = self.len();
        let offset = offset.min(len);
        match granularity {
            Granularity::Character => (offset, (offset + 1).min(len)),
            Granularity::Word => self.word_at(offset),
            _ => self.line_at(offset),
        }
    }

    fn line_at(&self, offset: u32) -> (u32, u32) {
        let index = self
            .row_starts
            .partition_point(|s| *s <= offset)
            .saturating_sub(1);
        match (self.row_starts.get(index), self.row_chars.get(index)) {
            (Some(start), Some(chars)) => (*start, start + chars),
            _ => (0, 0),
        }
    }

    fn word_at(&self, offset: u32) -> (u32, u32) {
        let chars: Vec<char> = self.text.chars().collect();
        let word = |c: char| c.is_alphanumeric() || c == '_';
        let at = offset as usize;
        if at >= chars.len() || !word(chars[at]) {
            return (offset, (offset + 1).min(chars.len() as u32));
        }
        let mut start = at;
        while start > 0 && word(chars[start - 1]) {
            start -= 1;
        }
        let mut end = at;
        while end < chars.len() && word(chars[end]) {
            end += 1;
        }
        (start as u32, end as u32)
    }
}

/// What changed between two accessible texts, in characters: the old text lost `start..removed_end` and the new text has `start..inserted_end` in its place. Telling assistive technology only this middle, not the whole text, keeps a screen reader from reading the page again on every key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextChange {
    pub start: u32,
    pub removed_end: u32,
    pub inserted_end: u32,
}

/// The changed middle between `old` and `new`, after their common prefix and suffix, or `None` when they are equal.
pub fn changed_middle(old: &str, new: &str) -> Option<TextChange> {
    if old == new {
        return None;
    }
    let (a, b): (Vec<char>, Vec<char>) = (old.chars().collect(), new.chars().collect());
    let prefix = a.iter().zip(&b).take_while(|(x, y)| x == y).count();
    let room = a.len().min(b.len()) - prefix;
    let suffix = a
        .iter()
        .rev()
        .zip(b.iter().rev())
        .take(room)
        .take_while(|(x, y)| x == y)
        .count();
    Some(TextChange {
        start: prefix as u32,
        removed_end: (a.len() - suffix) as u32,
        inserted_end: (b.len() - suffix) as u32,
    })
}

/// A selection as GTK wants it, start first, whichever way the user selected.
pub fn ordered(a: u32, b: u32) -> (u32, u32) {
    (a.min(b), a.max(b))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model() -> AccessibleModel {
        AccessibleModel::new(
            10,
            &["def x do".into(), "  你好 world".into(), "end".into()],
        )
    }

    #[test]
    fn rows_join_into_one_text_with_offsets_in_characters() {
        let m = model();
        assert_eq!(m.text, "def x do\n  你好 world\nend");
        assert_eq!(m.len(), 23);
        assert_eq!(m.contents(9, 13), "  你好");
        assert_eq!(m.offset_of_utf16(11, 4), Some(13));
        // Column 4 is after the first wide character: two spaces and 你 are three characters.
        assert_eq!(m.offset_of_col(11, 4), Some(12));
        assert_eq!(m.offset_of_col(9, 0), None);
    }

    #[test]
    fn granularities_find_their_span() {
        let m = model();
        assert_eq!(m.contents_at(1, Granularity::Character), (1, 2));
        assert_eq!(m.contents_at(1, Granularity::Word), (0, 3));
        assert_eq!(m.contents_at(12, Granularity::Line), (9, 19));
        assert_eq!(m.contents_at(22, Granularity::Line), (20, 23));
    }

    #[test]
    fn only_the_changed_middle_is_reported() {
        assert_eq!(changed_middle("abc\ndef", "abc\ndef"), None);
        // Typing one character in the middle of the page.
        assert_eq!(
            changed_middle("abc\ndef", "abc\ndxef"),
            Some(TextChange {
                start: 5,
                removed_end: 5,
                inserted_end: 6
            })
        );
        // A deletion, with repeated letters that must not overlap prefix and suffix.
        assert_eq!(
            changed_middle("aaaa", "aaa"),
            Some(TextChange {
                start: 3,
                removed_end: 4,
                inserted_end: 3
            })
        );
        assert_eq!(
            changed_middle("你好", "你们好"),
            Some(TextChange {
                start: 1,
                removed_end: 1,
                inserted_end: 2
            })
        );
    }

    #[test]
    fn a_reversed_selection_is_ordered() {
        assert_eq!(ordered(9, 4), (4, 9));
        assert_eq!(ordered(4, 9), (4, 9));
    }

    #[test]
    fn inline_object_spoken_description_appends_pixel_dimensions_for_decoded_images() {
        assert_eq!(
            inline_object_spoken_description(
                "Image 1, shot.png, PNG, 412 kilobytes",
                "Image 1",
                INLINE_OBJECT_IMAGE,
                None
            ),
            "Image 1, shot.png, PNG, 412 kilobytes"
        );
        assert_eq!(
            inline_object_spoken_description(
                "Image 1, shot.png, PNG, 412 kilobytes",
                "Image 1",
                INLINE_OBJECT_IMAGE,
                Some((1280, 720))
            ),
            "Image 1, shot.png, PNG, 412 kilobytes, 1280 by 720 pixels"
        );
        assert_eq!(
            inline_object_spoken_description("", "Image 2", INLINE_OBJECT_IMAGE, Some((64, 64))),
            "Image 2, 64 by 64 pixels"
        );
        assert_eq!(
            inline_object_spoken_description(
                "pasted 12 lines",
                "pasted 12 lines",
                2,
                Some((10, 10))
            ),
            "pasted 12 lines"
        );
    }
}
