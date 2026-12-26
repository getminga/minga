//! Where each grapheme of a row sits, in the display columns the BEAM assigned.
//!
//! The BEAM lays rows out on a cell grid and sends spans, cursors and selections in those columns, so the widget must put every grapheme on the column the BEAM counted, never where a font's advances would put it. The width rule here is `Minga.Core.Unicode.grapheme_width/1` (`lib/minga/core/unicode.ex`): a grapheme is as wide as its first codepoint, combining marks and zero-width characters are 0, East Asian wide and fullwidth characters and the emoji blocks are 2, and everything else is 1. Graphemes are extended grapheme clusters, as Elixir's `String.next_grapheme/1` reads them.

use unicode_segmentation::UnicodeSegmentation;

/// One grapheme of a row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cluster {
    /// Byte offset in the row text.
    pub byte: u32,
    /// Byte length.
    pub len: u32,
    /// The display column it starts at.
    pub col: u32,
    /// How many columns it takes: 0, 1 or 2.
    pub width: u8,
}

/// A row's graphemes, in logical order, with their columns.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RowColumns {
    clusters: Vec<Cluster>,
    width: u32,
}

impl RowColumns {
    pub fn new(text: &str) -> RowColumns {
        let mut clusters = Vec::new();
        let mut col = 0u32;
        // Printable ASCII is one grapheme and one column per byte, as the BEAM's own fast path assumes.
        if text.bytes().all(|b| (0x20..=0x7E).contains(&b)) {
            clusters.reserve(text.len());
            for byte in 0..text.len() as u32 {
                clusters.push(Cluster {
                    byte,
                    len: 1,
                    col: byte,
                    width: 1,
                });
            }
            col = text.len() as u32;
        } else {
            for (byte, grapheme) in text.grapheme_indices(true) {
                let width = grapheme_width(grapheme);
                clusters.push(Cluster {
                    byte: byte as u32,
                    len: grapheme.len() as u32,
                    col,
                    width,
                });
                col += u32::from(width);
            }
        }
        RowColumns {
            clusters,
            width: col,
        }
    }

    pub fn clusters(&self) -> &[Cluster] {
        &self.clusters
    }

    /// The row's width in columns.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// The grapheme that holds byte `byte`.
    pub fn cluster_at_byte(&self, byte: u32) -> Option<&Cluster> {
        let index = self.clusters.partition_point(|c| c.byte + c.len <= byte);
        self.clusters.get(index).filter(|c| c.byte <= byte)
    }

    /// The byte where column `col` starts: the first grapheme starting at or after it, or the end of the text.
    pub fn byte_at_col(&self, col: u32, text_len: usize) -> usize {
        let index = self.clusters.partition_point(|c| c.col < col);
        self.clusters
            .get(index)
            .map_or(text_len, |c| c.byte as usize)
    }

    /// The column where byte `byte` starts.
    pub fn col_at_byte(&self, byte: u32) -> u32 {
        match self.cluster_at_byte(byte) {
            Some(c) => c.col,
            None => self.width,
        }
    }
}

/// `Minga.Core.Unicode.grapheme_width/1`: the width of the grapheme's first codepoint.
pub fn grapheme_width(grapheme: &str) -> u8 {
    grapheme.chars().next().map_or(0, codepoint_width)
}

/// `Minga.Core.Unicode.codepoint_width/1`, clause for clause.
pub fn codepoint_width(c: char) -> u8 {
    let cp = c as u32;
    match cp {
        0..=0x1F | 0x7F => 0,
        0x0300..=0x036F | 0x1AB0..=0x1AFF | 0x1DC0..=0x1DFF | 0x20D0..=0x20FF | 0xFE20..=0xFE2F => {
            0
        }
        0x200B | 0x200C | 0x200D | 0xFEFF => 0,
        0xFE00..=0xFE0F | 0xE0100..=0xE01EF => 0,
        0x4E00..=0x9FFF
        | 0x3400..=0x4DBF
        | 0x20000..=0x2A6DF
        | 0x2A700..=0x2B73F
        | 0x2B740..=0x2B81F
        | 0x2B820..=0x2CEAF
        | 0x2CEB0..=0x2EBEF
        | 0x30000..=0x3134F => 2,
        0xF900..=0xFAFF | 0x2F800..=0x2FA1F => 2,
        0xAC00..=0xD7AF => 2,
        0x2E80..=0x2FFF => 2,
        0x3000..=0x33FF | 0xFE30..=0xFE6F => 2,
        0xFF01..=0xFF60 | 0xFFE0..=0xFFE6 => 2,
        0x1F1E0..=0x1F1FF | 0x1F300..=0x1F9FF | 0x1FA00..=0x1FA6F | 0x1FA70..=0x1FAFF => 2,
        _ => 1,
    }
}

/// Text from the wire as a string, with each byte of an invalid UTF-8 sequence replaced by U+FFFD, so the result keeps the BEAM's column count: it counts an invalid byte as one column (`grapheme_width/1`, "Partial or invalid UTF-8").
pub fn checked_text(bytes: &[u8]) -> std::borrow::Cow<'_, str> {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return std::borrow::Cow::Borrowed(text);
    }
    let mut out = String::with_capacity(bytes.len() + 8);
    for chunk in bytes.utf8_chunks() {
        out.push_str(chunk.valid());
        for _ in chunk.invalid() {
            out.push(char::REPLACEMENT_CHARACTER);
        }
    }
    std::borrow::Cow::Owned(out)
}

/// The character offset of `utf16` UTF-16 units into `text`, clamped to its end.
pub fn char_offset_of_utf16(text: &str, utf16: u32) -> u32 {
    let mut units = 0u32;
    let mut chars = 0u32;
    for c in text.chars() {
        if units >= utf16 {
            break;
        }
        units += c.len_utf16() as u32;
        chars += 1;
    }
    chars
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_display_column_cases_preserve_graphemes_and_byte_boundaries() {
        let fixture = include_str!("../../../test/fixtures/unicode/display_columns.tsv");
        for row in fixture.lines().filter(|line| !line.starts_with('#')) {
            let (name, tokens) = row.split_once('\t').unwrap();
            let mut text = String::new();
            let mut expected = Vec::new();
            let mut col = 0;
            for token in tokens.split_whitespace() {
                let (scalars, width) = token.split_once(':').unwrap();
                let width = width.parse().unwrap();
                let byte = text.len();
                text.extend(
                    scalars
                        .split('+')
                        .map(|hex| char::from_u32(u32::from_str_radix(hex, 16).unwrap()).unwrap()),
                );
                assert_eq!(grapheme_width(&text[byte..]), width, "{name}: {token}");
                expected.push(Cluster {
                    byte: byte as u32,
                    len: (text.len() - byte) as u32,
                    col,
                    width,
                });
                col += u32::from(width);
            }

            let columns = RowColumns::new(&text);
            assert_eq!(columns.clusters(), expected, "{name}: grapheme boundaries");
            assert_eq!(columns.width(), col, "{name}: row width");
            let mut previous_col = None;
            for cluster in expected {
                for byte in cluster.byte..cluster.byte + cluster.len {
                    assert_eq!(
                        columns.col_at_byte(byte),
                        cluster.col,
                        "{name}: byte {byte}"
                    );
                }
                if previous_col != Some(cluster.col) {
                    assert_eq!(
                        columns.byte_at_col(cluster.col, text.len()),
                        cluster.byte as usize,
                        "{name}: display column {}",
                        cluster.col
                    );
                }
                previous_col = Some(cluster.col);
            }
            assert_eq!(columns.col_at_byte(text.len() as u32), col, "{name}: end");
        }
    }

    fn cols(text: &str) -> Vec<(u32, u8)> {
        RowColumns::new(text)
            .clusters()
            .iter()
            .map(|c| (c.col, c.width))
            .collect()
    }

    #[test]
    fn ascii_is_one_column_a_byte() {
        assert_eq!(cols("ab"), [(0, 1), (1, 1)]);
        assert_eq!(RowColumns::new("abc").width(), 3);
    }

    #[test]
    fn wide_combining_emoji_and_rtl_take_the_beams_columns() {
        // CJK is two columns each.
        assert_eq!(cols("你好"), [(0, 2), (2, 2)]);
        // A combining mark joins its base into one grapheme of the base's width.
        assert_eq!(cols("e\u{301}x"), [(0, 1), (1, 1)]);
        // An emoji with a skin tone modifier is one grapheme, two columns.
        assert_eq!(cols("👍🏽a"), [(0, 2), (2, 1)]);
        // A ZWJ family is one grapheme as wide as its first person.
        assert_eq!(cols("👩\u{200D}👩\u{200D}👧!"), [(0, 2), (2, 1)]);
        // Right-to-left letters keep logical order and one column each: the widget never reorders a row.
        assert_eq!(cols("שלום"), [(0, 1), (1, 1), (2, 1), (3, 1)]);
        // A tab is width zero here, as in the BEAM's raw width.
        assert_eq!(cols("\tx"), [(0, 0), (0, 1)]);
    }

    #[test]
    fn byte_and_column_lookups_agree() {
        let text = "a你b";
        let columns = RowColumns::new(text);
        assert_eq!(columns.byte_at_col(0, text.len()), 0);
        assert_eq!(columns.byte_at_col(1, text.len()), 1);
        // Column 2 is inside the wide grapheme, so the next grapheme starts the run.
        assert_eq!(columns.byte_at_col(2, text.len()), 4);
        assert_eq!(columns.byte_at_col(9, text.len()), text.len());
        assert_eq!(columns.col_at_byte(4), 3);
        assert_eq!(columns.col_at_byte(2), 1);
    }

    #[test]
    fn invalid_utf8_keeps_one_column_a_byte() {
        let text = checked_text(&[b'a', 0xFF, 0xFE, b'b']);
        assert_eq!(text, "a\u{FFFD}\u{FFFD}b");
        assert_eq!(RowColumns::new(&text).width(), 4);
        assert!(matches!(
            checked_text(b"ok"),
            std::borrow::Cow::Borrowed("ok")
        ));
    }

    #[test]
    fn utf16_offsets_become_character_offsets() {
        assert_eq!(char_offset_of_utf16("a😀b", 3), 2);
        assert_eq!(char_offset_of_utf16("ab", 9), 2);
    }
}
