//! What the editor widget reads: a small read-only view of one window's committed content.
//!
//! The app shell implements [`EditorSource`] over the committed model and the sample binary and tests implement it over `minga-wire`'s decoded rows ([`super::wire_source::WireSource`]). The widget never writes through it and never keeps a borrow past one draw, so a new frame is published by handing the widget a new source.
//!
//! Every row index here is a *presented* row: rows in the order they show, with rows a closed fold hides already left out. Columns are display columns as the BEAM assigned them (`docs/GUI_PROTOCOL.md`, "Span columns are in display column coordinates").

use minga_wire::hand::set_cursor_shape::CursorShape;

use super::authorship::AuthorMark;
use crate::style::Rgb;

/// The text attribute bits of a span (`docs/GUI_PROTOCOL.md`, 0x80 "Attrs bits").
pub mod attrs {
    pub const BOLD: u8 = 1 << 0;
    pub const ITALIC: u8 = 1 << 1;
    pub const UNDERLINE: u8 = 1 << 2;
    pub const STRIKETHROUGH: u8 = 1 << 3;
    pub const CURL_UNDERLINE: u8 = 1 << 4;
}

/// One highlight span of a row: a run of display columns with a foreground, an optional background and text attributes, as the BEAM resolved them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SpanStyle {
    pub start_col: u16,
    pub end_col: u16,
    /// `None` when the span uses the theme's default editor foreground (`fg` of 0 on the wire).
    pub fg: Option<Rgb>,
    /// `None` when the span paints no background (`bg` of 0 on the wire).
    pub bg: Option<Rgb>,
    /// The [`attrs`] bits.
    pub attrs: u8,
    /// The wire `font_weight`; 6 or more is bold, as in the macOS app.
    pub font_weight: u8,
    /// The font the span is drawn in: 0 is the primary font, and any other id is the family a `register_font` named ([`super::text::FontSpec::registered`]).
    pub font_id: u8,
}

impl SpanStyle {
    pub fn bold(&self) -> bool {
        self.attrs & attrs::BOLD != 0 || self.font_weight >= 6
    }

    pub fn italic(&self) -> bool {
        self.attrs & attrs::ITALIC != 0
    }
}

/// Something a row draws in place of its text between two display columns, such as an image marker in the composer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InlineObject {
    pub start_col: u16,
    pub end_col: u16,
    /// The wire kind: 1 is an image. A kind the widget does not know keeps its label as ordinary text.
    pub kind: u8,
    pub object_id: u32,
    pub label: String,
    pub accessibility_label: String,
}

/// The inline object kind the widget draws as a capsule.
pub const INLINE_OBJECT_IMAGE: u8 = 1;

/// One presented row.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Row<'a> {
    /// The BEAM's stable row identity.
    pub row_id: u64,
    /// The BEAM's hash of everything a row reference leaves out: text, spans and inline objects. Equal id and hash mean an equal row, so the widget reuses its drawing.
    pub content_hash: u32,
    /// The wire row type (0 normal, 1 fold start, 2 virtual line, 3 block decoration, 4 wrap continuation).
    pub row_type: u8,
    /// The row's text, already checked as UTF-8 by the source.
    pub text: std::borrow::Cow<'a, str>,
    pub spans: Vec<SpanStyle>,
    pub inline_objects: Vec<InlineObject>,
}

/// The editing caret the BEAM committed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Caret {
    pub row: usize,
    pub col: u16,
    pub shape: CursorShape,
}

/// The selection kind (`docs/GUI_PROTOCOL.md`, 0x80 selection section).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SelectionKind {
    Char,
    Line,
    Block,
}

/// A selection in presented rows. Columns end before `end_col`, as the macOS app draws them.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Selection {
    pub kind: SelectionKind,
    pub start_row: usize,
    pub start_col: u16,
    pub end_row: usize,
    pub end_col: u16,
}

/// A diagnostic underline (`docs/GUI_PROTOCOL.md`, 0x80 diagnostic ranges).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Diagnostic {
    pub start_row: usize,
    pub start_col: u16,
    pub end_row: usize,
    pub end_col: u16,
    /// 0 error, 1 warning, 2 info, 3 hint.
    pub severity: u8,
}

/// Minga's edit caret and its label chip (0x80 section 0x11).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MingaCaret {
    pub row: usize,
    pub col: u32,
    pub label_col: u32,
    /// The chip's text; empty means "Minga".
    pub label: String,
    /// The task's accessible name.
    pub title: String,
    /// The opaque `execute_command` action a click on the chip sends.
    pub target: String,
}

/// How the gutter is laid out, in cells (`gui_gutter` section 0x02).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct GutterLayout {
    /// Cells for line numbers, including one spacing cell; 0 when numbers are hidden.
    pub line_number_width: u16,
    /// 0 for no signs, 2 for signs, 3 for signs and a fold column.
    pub sign_col_width: u16,
}

impl GutterLayout {
    pub fn cells(&self) -> u16 {
        self.line_number_width + self.sign_col_width
    }
}

/// A gutter sign (`docs/GUI_PROTOCOL.md`, 0x7B "Sign type values").
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Sign {
    GitAdded,
    GitModified,
    GitDeleted,
    /// A diff view's removed line, drawn as `-`.
    GitRemoved,
    /// An annotation icon in its own colour.
    Annotation {
        text: String,
        fg: Rgb,
    },
}

/// The fold column's mark.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FoldMark {
    /// A closed fold: `▸`.
    Closed,
    /// An open fold on the cursor line: `▾`.
    Open,
}

/// What one row's gutter shows.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GutterCell {
    /// The number to show, already made relative or absolute.
    pub number: Option<u32>,
    /// The row is the cursor line: the number takes the current-line colour.
    pub current: bool,
    /// The number is bold (the cursor line, except in relative style).
    pub bold: bool,
    pub sign: Option<Sign>,
    pub fold: Option<FoldMark>,
}

/// Line number style (`docs/GUI_PROTOCOL.md`, 0x7B "Line number style values").
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LineNumberStyle {
    #[default]
    Hybrid,
    Absolute,
    Relative,
    None,
}

impl LineNumberStyle {
    pub fn from_wire(raw: u8) -> LineNumberStyle {
        match raw {
            1 => LineNumberStyle::Absolute,
            2 => LineNumberStyle::Relative,
            3 => LineNumberStyle::None,
            _ => LineNumberStyle::Hybrid,
        }
    }
}

impl GutterCell {
    /// The number, current flag and bold flag for a source line, as the macOS app computes them (`CoreTextMetalRenderer+Gutter.swift`, `gutterNumberString`).
    pub fn numbered(line: u32, cursor_line: u32, style: LineNumberStyle) -> GutterCell {
        let current = line == cursor_line;
        let relative = line.abs_diff(cursor_line);
        let number = match style {
            LineNumberStyle::Absolute => Some(line + 1),
            LineNumberStyle::Relative => Some(relative),
            LineNumberStyle::Hybrid if current => Some(line + 1),
            LineNumberStyle::Hybrid => Some(relative),
            LineNumberStyle::None => None,
        };
        GutterCell {
            number,
            current,
            bold: current && style != LineNumberStyle::Relative && number.is_some(),
            sign: None,
            fold: None,
        }
    }
}

/// A line annotation drawn after a row's text (`docs/GUI_PROTOCOL.md`, 0x80 section 0x07, and 0xA9 annotations).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LineAnnotation {
    /// The wire kind: 0 inline pill, 1 inline text, 2 gutter icon. The widget draws a kind it does not know as a pill, as macOS does (`ProtocolDecoder+Editor.swift` line 874).
    pub kind: u8,
    pub fg: Rgb,
    pub bg: Rgb,
    pub text: String,
}

/// Annotation kinds the widget treats specially; every other kind is a pill.
pub mod annotation_kind {
    pub const INLINE_TEXT: u8 = 1;
    pub const GUTTER_ICON: u8 = 2;
}

/// One window's indent guides (`gui_indent_guides`, 0x91).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct IndentGuides {
    pub tab_width: u8,
    /// The column of the guide that holds the cursor.
    pub active_col: Option<u16>,
    /// Guide columns from the start of the content.
    pub cols: Vec<u16>,
}

/// What the BEAM resolved for assistive technology (0x80 section 0x0C): the caret and selection as row-local UTF-16 offsets, and the pane's label.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Accessibility {
    pub cursor: Option<(usize, u32)>,
    /// `(row, start_utf16, end_utf16)` per selected range.
    pub selections: Vec<(usize, u32, u32)>,
    pub label: String,
}

/// One window's committed content, read by the editor widget.
pub trait EditorSource {
    /// How many presented rows there are.
    fn row_count(&self) -> usize;

    /// The presented row at `index`, or `None` past the end.
    fn row(&self, index: usize) -> Option<Row<'_>>;

    /// The identity of the row at `index` without its text, so the widget can find a cached drawing without reading the row.
    fn row_identity(&self, index: usize) -> Option<(u64, u32)>;

    /// The presented row the BEAM put at the top of the pane.
    fn top_row(&self) -> usize;

    /// The display column the BEAM scrolled the text to (`scroll_left`).
    fn scroll_left(&self) -> u16 {
        0
    }

    /// The caret, or `None` when the BEAM hid it.
    fn caret(&self) -> Option<Caret>;

    fn selection(&self) -> Option<Selection> {
        None
    }

    /// The cursorline row and its background.
    fn cursorline(&self) -> Option<(usize, Rgb)> {
        None
    }

    fn diagnostics(&self) -> &[Diagnostic] {
        &[]
    }

    fn minga_caret(&self) -> Option<MingaCaret> {
        None
    }

    fn gutter_layout(&self) -> GutterLayout {
        GutterLayout::default()
    }

    /// What the gutter shows beside the row at `index`.
    fn gutter(&self, index: usize) -> GutterCell {
        let _ = index;
        GutterCell::default()
    }

    fn indent_guides(&self) -> Option<&IndentGuides> {
        None
    }

    /// The indent level of the row at `index`, when the BEAM sent levels; guides then show only in that row's leading whitespace.
    fn indent_level(&self, index: usize) -> Option<u8> {
        let _ = index;
        None
    }

    fn accessibility(&self) -> Option<&Accessibility> {
        None
    }

    /// The window's `content_epoch`. Cached row drawings are keyed by it with the row's identity, as macOS keys its textures by `window_id + content_epoch + row_id + content_hash` (`docs/GUI_PROTOCOL.md`), so a new epoch never reuses an old drawing.
    fn content_epoch(&self) -> u32 {
        0
    }

    /// The authorship strand beside the row at `index` (`docs/GUI_PROTOCOL.md`, `gui_gutter` authorship). `pin` is true for the first source row the pane shows, where a region that started above keeps its head.
    /// The source line of the row at `index`, for rows that show one.
    fn source_line(&self, index: usize) -> Option<u32> {
        let _ = index;
        None
    }

    fn authorship(&self, index: usize, pin: bool) -> Option<AuthorMark> {
        let _ = (index, pin);
        None
    }

    /// The line annotations drawn after the row at `index`, in the order sent.
    fn annotations(&self, index: usize) -> Vec<LineAnnotation> {
        let _ = index;
        Vec::new()
    }
}

/// A source with no rows: the widget before its first frame.
#[derive(Clone, Copy, Debug, Default)]
pub struct EmptySource;

impl EditorSource for EmptySource {
    fn row_count(&self) -> usize {
        0
    }

    fn row(&self, _index: usize) -> Option<Row<'_>> {
        None
    }

    fn row_identity(&self, _index: usize) -> Option<(u64, u32)> {
        None
    }

    fn top_row(&self) -> usize {
        0
    }

    fn caret(&self) -> Option<Caret> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_numbers_follow_the_macos_rule() {
        let hybrid = |line| GutterCell::numbered(line, 10, LineNumberStyle::Hybrid);
        assert_eq!((hybrid(10).number, hybrid(10).bold), (Some(11), true));
        assert_eq!((hybrid(7).number, hybrid(7).bold), (Some(3), false));
        let relative = GutterCell::numbered(10, 10, LineNumberStyle::Relative);
        assert_eq!(
            (relative.number, relative.current, relative.bold),
            (Some(0), true, false)
        );
        assert_eq!(
            GutterCell::numbered(3, 10, LineNumberStyle::Absolute).number,
            Some(4)
        );
        assert_eq!(
            GutterCell::numbered(3, 10, LineNumberStyle::None).number,
            None
        );
    }
}
