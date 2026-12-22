//! The rows of `gui_window_content` (0x80), `gui_window_viewport_delta` (0xA1) and `gui_window_rows_delta` (0xA2), and the sections the three share.
//!
//! Rows are the hot path of the frontend, so they are read the way the #5398 trial read them: one buffer per row section and a small fixed-size `RowRef` of offsets per row, with no allocation per row. Text, spans and inline-object labels stay in the buffer and are read from it when a row is drawn.
//!
//! The decoded command owns that buffer rather than borrowing the packet. Every hand `decode` returns a value with no lifetime, because `Command` has none, and the model has to keep a row long after the reader thread has reused its packet. So each row section is copied once, whole, into a `RowBuffer`, and the model can move the buffer behind its own shared pointer and keep the `RowRef`s without copying any row again. Offsets count from the start of that buffer.
//!
//! The wire crate checks bounds and framing only. Whether a row's `source_lines` fits its type and the store mode, whether ids repeat, whether splices are ordered and add up, and whether an A2 carries both row forms are frame-transaction checks, made by the model with the committed store in hand.

use crate::codec::{Cursor, ErrorKind};
use crate::generated::decode::{
    decode_gui_window_content_accessibility, decode_gui_window_content_annotations,
    decode_gui_window_content_cursorline, decode_gui_window_content_diagnostic_ranges,
    decode_gui_window_content_document_highlights, decode_gui_window_content_file_icon,
    decode_gui_window_content_file_identity, decode_gui_window_content_geometry,
    decode_gui_window_content_hidden_rows, decode_gui_window_content_minga_cursor,
    decode_gui_window_content_minga_cursors, decode_gui_window_content_review_frame,
    decode_gui_window_content_review_source, decode_gui_window_content_scroll_presentation,
    decode_gui_window_content_search_matches, decode_gui_window_content_selection, decode_span,
};
use crate::generated::messages::{
    Annotation, DiagnosticRange, DocumentHighlight, GuiWindowContentAccessibility,
    GuiWindowContentCursorline, GuiWindowContentFileIcon, GuiWindowContentFileIdentity,
    GuiWindowContentGeometry, GuiWindowContentMingaCursor, GuiWindowContentReviewFrame,
    GuiWindowContentReviewSource, GuiWindowContentScrollPresentation, GuiWindowContentSelection,
    HiddenRowRange, PaneMingaCursor, SearchMatch, Span,
};

/// The size of one span on the wire: `start_col(2) + end_col(2) + fg(3) + bg(3) + attrs(1) + font_weight(1) + font_id(1)`.
pub const SPAN_BYTES: usize = 13;
/// The smallest full row: its fixed fields, an empty text, and zero spans and inline objects.
const MIN_ROW_BYTES: usize = 29;
/// The smallest row entry: a ref, `entry_type(1) + row_id(8) + content_hash(4)`.
const MIN_ENTRY_BYTES: usize = 13;
/// The smallest inline object: its fixed fields and two empty labels.
const MIN_INLINE_OBJECT_BYTES: usize = 13;
/// The smallest splice: `start_index(4) + delete_count(4) + insert_count(4)` and no entries.
const MIN_SPLICE_BYTES: usize = 12;

/// Row entry tag for a ref to a row the frontend already holds.
const ENTRY_REF: u8 = 0;
/// Row entry tag for a full row.
const ENTRY_FULL: u8 = 1;

/// A run of bytes in a `RowBuffer`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ByteRange {
    pub start: u32,
    pub len: u32,
}

/// One full row, as offsets into the `RowBuffer` it was decoded with.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RowRef {
    pub row_type: u8,
    pub row_id: u64,
    pub buf_line: u32,
    pub content_hash: u32,
    pub source_lines: u32,
    /// The row's text bytes, as sent. Checking UTF-8 is the model's job.
    pub text: ByteRange,
    /// Where the row's first span starts in the buffer; the spans are `span_count` runs of `SPAN_BYTES`.
    pub spans_start: u32,
    pub span_count: u16,
    /// The index of the row's first inline object in the buffer's inline-object list.
    pub inline_objects_start: u32,
    pub inline_object_count: u16,
}

/// One inline object, with its labels as offsets into the `RowBuffer`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct InlineObjectRef {
    pub start_col: u16,
    pub end_col: u16,
    pub kind: u8,
    pub object_id: u32,
    pub label: ByteRange,
    pub accessibility_label: ByteRange,
}

/// One entry of an A1 or A2 row list: a ref to a row the frontend holds, matched by `row_id` and `content_hash`, or a full row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowEntry {
    Ref { row_id: u64, content_hash: u32 },
    Full(RowRef),
}

/// The bytes of one row section, which every `RowRef` and `InlineObjectRef` decoded from it points into.
///
/// Only the decoders here build one, so the offsets in the refs decoded with it are in range. The readers still return `None` for a range that is not, so a ref used with the wrong buffer cannot panic.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RowBuffer {
    bytes: Vec<u8>,
    inline_objects: Vec<InlineObjectRef>,
}

impl RowBuffer {
    /// Every byte of the row section, from its first byte after the section header.
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }

    /// The bytes `range` names, or `None` when it runs past the buffer.
    pub fn get(&self, range: ByteRange) -> Option<&[u8]> {
        // In `u64`, so the sum cannot overflow on any target.
        let end = range.start as u64 + range.len as u64;
        if end > self.bytes.len() as u64 {
            return None;
        }
        Some(&self.bytes[range.start as usize..end as usize])
    }

    /// The row's text bytes.
    pub fn text(&self, row: &RowRef) -> Option<&[u8]> {
        self.get(row.text)
    }

    /// The row's span at `index`, read from the buffer.
    pub fn span(&self, row: &RowRef, index: u16) -> Option<Span> {
        if index >= row.span_count {
            return None;
        }
        let start = row.spans_start as u64 + index as u64 * SPAN_BYTES as u64;
        let end = start + SPAN_BYTES as u64;
        if end > self.bytes.len() as u64 {
            return None;
        }
        let mut cursor = Cursor {
            bytes: &self.bytes[..end as usize],
            pos: start as usize,
        };
        decode_span(&mut cursor).ok()
    }

    /// The row's inline object at `index`.
    pub fn inline_object(&self, row: &RowRef, index: u16) -> Option<&InlineObjectRef> {
        if index >= row.inline_object_count {
            return None;
        }
        let at = row.inline_objects_start as u64 + index as u64;
        if at >= self.inline_objects.len() as u64 {
            return None;
        }
        Some(&self.inline_objects[at as usize])
    }
}

/// Section 0x02 of `gui_window_content`: every row, in store order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RowList {
    pub buffer: RowBuffer,
    pub rows: Vec<RowRef>,
}

/// Section 0x02 of `gui_window_viewport_delta`, and the legacy section 0x02 of `gui_window_rows_delta`: every row as a ref or a full row, in store order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RowEntryList {
    pub buffer: RowBuffer,
    pub entries: Vec<RowEntry>,
}

/// One splice of `gui_window_rows_delta` section 0x0B. Its inserted entries are `entry_count` entries of `RowSplices::entries` from `entries_start`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct RowSplice {
    pub start_index: u32,
    pub delete_count: u32,
    pub entries_start: u32,
    pub entry_count: u32,
}

/// Section 0x0B of `gui_window_rows_delta`: splices against the immutable base the frontend holds.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RowSplices {
    pub base_row_count: u32,
    pub result_row_count: u32,
    pub splices: Vec<RowSplice>,
    /// The inserted entries of every splice, in order.
    pub entries: Vec<RowEntry>,
    pub buffer: RowBuffer,
}

impl RowSplices {
    /// The entries `splice` inserts.
    pub fn insert_entries(&self, splice: &RowSplice) -> Option<&[RowEntry]> {
        let end = splice.entries_start as u64 + splice.entry_count as u64;
        if end > self.entries.len() as u64 {
            return None;
        }
        Some(&self.entries[splice.entries_start as usize..end as usize])
    }
}

/// The sections 0x80, A1 and A2 share after their header and rows. Each is `None` when the command does not carry it; what an absent section means differs between a full 0x80 and a delta (`docs/GUI_PROTOCOL.md`), and is the model's to apply.
///
/// A1 and A2 carry the same section layouts as 0x80, so all three use the 0x80 section types.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WindowSections {
    pub selection: Option<GuiWindowContentSelection>,
    pub search_matches: Option<Vec<SearchMatch>>,
    pub diagnostic_ranges: Option<Vec<DiagnosticRange>>,
    pub document_highlights: Option<Vec<DocumentHighlight>>,
    pub annotations: Option<Vec<Annotation>>,
    pub geometry: Option<GuiWindowContentGeometry>,
    pub cursorline: Option<GuiWindowContentCursorline>,
    pub scroll_presentation: Option<GuiWindowContentScrollPresentation>,
    pub accessibility: Option<GuiWindowContentAccessibility>,
    pub hidden_rows: Option<Vec<HiddenRowRange>>,
    pub file_identity: Option<GuiWindowContentFileIdentity>,
    pub review_source: Option<GuiWindowContentReviewSource>,
    pub review_frame: Option<GuiWindowContentReviewFrame>,
    pub minga_cursor: Option<GuiWindowContentMingaCursor>,
    pub minga_cursors: Option<Vec<PaneMingaCursor>>,
    pub file_icon: Option<GuiWindowContentFileIcon>,
}

/// Decodes one shared section into `sections`, or skips it when `id` is not one of them. A later copy of a section replaces an earlier one, as in the generated sectioned decoders.
pub fn decode_window_section(
    id: u8,
    section: &mut Cursor<'_>,
    sections: &mut WindowSections,
) -> Result<(), ErrorKind> {
    match id {
        0x03 => match decode_gui_window_content_selection(section) {
            Ok(v) => sections.selection = Some(v),
            Err(e) => return Err(e),
        },
        0x04 => match decode_gui_window_content_search_matches(section) {
            Ok(v) => sections.search_matches = Some(v),
            Err(e) => return Err(e),
        },
        0x05 => match decode_gui_window_content_diagnostic_ranges(section) {
            Ok(v) => sections.diagnostic_ranges = Some(v),
            Err(e) => return Err(e),
        },
        0x06 => match decode_gui_window_content_document_highlights(section) {
            Ok(v) => sections.document_highlights = Some(v),
            Err(e) => return Err(e),
        },
        0x07 => match decode_gui_window_content_annotations(section) {
            Ok(v) => sections.annotations = Some(v),
            Err(e) => return Err(e),
        },
        0x08 => match decode_gui_window_content_geometry(section) {
            Ok(v) => sections.geometry = Some(v),
            Err(e) => return Err(e),
        },
        0x09 => match decode_gui_window_content_cursorline(section) {
            Ok(v) => sections.cursorline = Some(v),
            Err(e) => return Err(e),
        },
        0x0A => match decode_gui_window_content_scroll_presentation(section) {
            Ok(v) => sections.scroll_presentation = Some(v),
            Err(e) => return Err(e),
        },
        0x0C => match decode_gui_window_content_accessibility(section) {
            Ok(v) => sections.accessibility = Some(v),
            Err(e) => return Err(e),
        },
        0x0D => match decode_gui_window_content_hidden_rows(section) {
            Ok(v) => sections.hidden_rows = Some(v),
            Err(e) => return Err(e),
        },
        0x0E => match decode_gui_window_content_file_identity(section) {
            Ok(v) => sections.file_identity = Some(v),
            Err(e) => return Err(e),
        },
        0x0F => match decode_gui_window_content_review_source(section) {
            Ok(v) => sections.review_source = Some(v),
            Err(e) => return Err(e),
        },
        0x10 => match decode_gui_window_content_review_frame(section) {
            Ok(v) => sections.review_frame = Some(v),
            Err(e) => return Err(e),
        },
        0x11 => match decode_gui_window_content_minga_cursor(section) {
            Ok(v) => sections.minga_cursor = Some(v),
            Err(e) => return Err(e),
        },
        0x12 => match decode_gui_window_content_minga_cursors(section) {
            Ok(v) => sections.minga_cursors = Some(v),
            Err(e) => return Err(e),
        },
        0x13 => match decode_gui_window_content_file_icon(section) {
            Ok(v) => sections.file_icon = Some(v),
            Err(e) => return Err(e),
        },
        _ => section.pos = section.bytes.len(),
    }
    Ok(())
}

/// Copies the rest of `section` into a buffer of its own: one allocation and one copy for the whole row section. `section` was cut to its declared length before this runs, so the length is already checked against the packet.
///
/// `Vec::extend_from_slice` here is the one standard-library primitive in this crate outside `codec.rs`. The Aeneas ticket for the wire crate (#5461) must model or axiomatize it: it appends a copy of the slice and leaves the existing bytes unchanged.
fn copy_rest(section: &Cursor<'_>) -> Result<Vec<u8>, ErrorKind> {
    if section.pos > section.bytes.len() {
        return Err(ErrorKind::UnexpectedEnd);
    }
    let mut bytes = Vec::with_capacity(section.bytes.len() - section.pos);
    // One `memcpy`. A per-byte loop, as `Cursor::read_bytes` uses, costs several milliseconds on a 10 MB keyframe.
    bytes.extend_from_slice(&section.bytes[section.pos..]);
    Ok(bytes)
}

/// Decodes `gui_window_content` section 0x02: `row_count(4)`, then full rows.
pub fn decode_row_list(section: &mut Cursor<'_>) -> Result<RowList, ErrorKind> {
    let base = section.pos;
    let bytes = match copy_rest(section) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut inline_objects = Vec::new();
    let mut cursor = Cursor::new(&bytes);
    let rows = match read_rows(&mut cursor, &mut inline_objects) {
        Ok(v) => v,
        Err(e) => {
            section.pos = base + cursor.pos;
            return Err(e);
        }
    };
    section.pos = base + cursor.pos;
    Ok(RowList {
        buffer: RowBuffer {
            bytes,
            inline_objects,
        },
        rows,
    })
}

/// Decodes an A1 section 0x02 or a legacy A2 section 0x02: `row_count(4)`, then tagged entries.
pub fn decode_row_entry_list(section: &mut Cursor<'_>) -> Result<RowEntryList, ErrorKind> {
    let base = section.pos;
    let bytes = match copy_rest(section) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut inline_objects = Vec::new();
    let mut cursor = Cursor::new(&bytes);
    let mut entries = Vec::new();
    match read_entries_u32(&mut cursor, &mut inline_objects, &mut entries) {
        Ok(_) => {}
        Err(e) => {
            section.pos = base + cursor.pos;
            return Err(e);
        }
    }
    section.pos = base + cursor.pos;
    Ok(RowEntryList {
        buffer: RowBuffer {
            bytes,
            inline_objects,
        },
        entries,
    })
}

/// Decodes `gui_window_rows_delta` section 0x0B: `base_row_count(4) + result_row_count(4) + splice_count(4)`, then each splice as `start_index(4) + delete_count(4) + insert_count(4)` and its tagged entries.
pub fn decode_row_splices(section: &mut Cursor<'_>) -> Result<RowSplices, ErrorKind> {
    let base = section.pos;
    let bytes = match copy_rest(section) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let mut inline_objects = Vec::new();
    let mut entries = Vec::new();
    let mut cursor = Cursor::new(&bytes);
    let (base_row_count, result_row_count, splices) =
        match read_splices(&mut cursor, &mut inline_objects, &mut entries) {
            Ok(v) => v,
            Err(e) => {
                section.pos = base + cursor.pos;
                return Err(e);
            }
        };
    section.pos = base + cursor.pos;
    Ok(RowSplices {
        base_row_count,
        result_row_count,
        splices,
        entries,
        buffer: RowBuffer {
            bytes,
            inline_objects,
        },
    })
}

fn read_splices(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
    entries: &mut Vec<RowEntry>,
) -> Result<(u32, u32, Vec<RowSplice>), ErrorKind> {
    let base_row_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let result_row_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let splice_count = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if splice_count > cursor.remaining() / MIN_SPLICE_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut splices = Vec::with_capacity(splice_count);
    let mut index = 0;
    while index < splice_count {
        match read_splice(cursor, inline_objects, entries) {
            Ok(v) => splices.push(v),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok((base_row_count, result_row_count, splices))
}

/// Reads one splice, appending its entries to `entries`.
fn read_splice(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
    entries: &mut Vec<RowEntry>,
) -> Result<RowSplice, ErrorKind> {
    let start_index = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let delete_count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let entries_start = entries.len() as u32;
    let entry_count = match read_entries_u32(cursor, inline_objects, entries) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(RowSplice {
        start_index,
        delete_count,
        entries_start,
        entry_count,
    })
}

/// Reads a `u32` count and that many full rows.
fn read_rows(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
) -> Result<Vec<RowRef>, ErrorKind> {
    let count = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    if count > cursor.remaining() / MIN_ROW_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let mut rows = Vec::with_capacity(count);
    let mut index = 0;
    while index < count {
        match read_row(cursor, inline_objects) {
            Ok(row) => rows.push(row),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(rows)
}

/// Reads a `u32` count and that many tagged entries onto `entries`, and returns the count.
fn read_entries_u32(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
    entries: &mut Vec<RowEntry>,
) -> Result<u32, ErrorKind> {
    let count = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if count as usize > cursor.remaining() / MIN_ENTRY_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    entries.reserve(count as usize);
    let mut index = 0;
    while index < count {
        match read_entry(cursor, inline_objects) {
            Ok(entry) => entries.push(entry),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(count)
}

/// Reads one tagged entry: `entry_type(1)`, then `row_id(8) + content_hash(4)` for a ref or a full row.
fn read_entry(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
) -> Result<RowEntry, ErrorKind> {
    let entry_type = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    match entry_type {
        ENTRY_REF => {
            let row_id = match cursor.read_u64() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            let content_hash = match cursor.read_u32() {
                Ok(v) => v,
                Err(e) => return Err(e),
            };
            Ok(RowEntry::Ref {
                row_id,
                content_hash,
            })
        }
        ENTRY_FULL => match read_row(cursor, inline_objects) {
            Ok(row) => Ok(RowEntry::Full(row)),
            Err(e) => Err(e),
        },
        _ => {
            // Point at the tag, not past it.
            cursor.pos -= 1;
            Err(ErrorKind::UnknownEnumValue)
        }
    }
}

/// Reads one full row: `row_type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text + span_count(2) + spans + inline_object_count(2) + inline objects`. Text and spans are skipped over and kept as offsets; inline objects go onto `inline_objects`.
fn read_row(
    cursor: &mut Cursor<'_>,
    inline_objects: &mut Vec<InlineObjectRef>,
) -> Result<RowRef, ErrorKind> {
    let row_type = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let row_id = match cursor.read_u64() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let buf_line = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let content_hash = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let source_lines = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let text_len = match cursor.read_u32() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let text = match read_range(cursor, text_len) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let span_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if span_count as usize > cursor.remaining() / SPAN_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let spans_start = cursor.pos as u32;
    match cursor.skip(span_count as usize * SPAN_BYTES) {
        Ok(()) => {}
        Err(e) => return Err(e),
    }
    let inline_object_count = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    if inline_object_count as usize > cursor.remaining() / MIN_INLINE_OBJECT_BYTES {
        return Err(ErrorKind::CountExceedsWindow);
    }
    let inline_objects_start = inline_objects.len() as u32;
    let mut index = 0;
    while index < inline_object_count {
        match read_inline_object(cursor) {
            Ok(object) => inline_objects.push(object),
            Err(e) => return Err(e),
        }
        index += 1;
    }
    Ok(RowRef {
        row_type,
        row_id,
        buf_line,
        content_hash,
        source_lines,
        text,
        spans_start,
        span_count,
        inline_objects_start,
        inline_object_count,
    })
}

/// Reads one inline object: `start_col(2) + end_col(2) + kind(1) + object_id(4) + label(string16) + accessibility_label(string16)`.
fn read_inline_object(cursor: &mut Cursor<'_>) -> Result<InlineObjectRef, ErrorKind> {
    let start_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let end_col = match cursor.read_u16() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let kind = match cursor.read_u8() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let object_id = match cursor.read_u32() {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let label_len = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let label = match read_range(cursor, label_len) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    let accessibility_len = match cursor.read_u16() {
        Ok(v) => v as usize,
        Err(e) => return Err(e),
    };
    let accessibility_label = match read_range(cursor, accessibility_len) {
        Ok(v) => v,
        Err(e) => return Err(e),
    };
    Ok(InlineObjectRef {
        start_col,
        end_col,
        kind,
        object_id,
        label,
        accessibility_label,
    })
}

/// Moves past `len` bytes and returns where they are. The buffer is one section, whose length is a `u32`, so every offset fits one.
fn read_range(cursor: &mut Cursor<'_>, len: usize) -> Result<ByteRange, ErrorKind> {
    let start = cursor.pos;
    match cursor.skip(len) {
        Ok(()) => Ok(ByteRange {
            start: start as u32,
            len: len as u32,
        }),
        Err(e) => Err(e),
    }
}

#[cfg(test)]
pub(crate) mod golden {
    //! Turns decoded rows and shared sections into golden values keyed as `beam_to_frontend.json` writes them. The shared sections go through the generated encoder and the generated golden decoder, so their keys come from the schema rather than from here.

    use super::*;
    use crate::codec::TooLarge;
    use crate::generated::encode::{
        encode_gui_window_content_accessibility, encode_gui_window_content_annotations,
        encode_gui_window_content_cursorline, encode_gui_window_content_diagnostic_ranges,
        encode_gui_window_content_document_highlights, encode_gui_window_content_file_icon,
        encode_gui_window_content_file_identity, encode_gui_window_content_geometry,
        encode_gui_window_content_hidden_rows, encode_gui_window_content_minga_cursor,
        encode_gui_window_content_minga_cursors, encode_gui_window_content_review_frame,
        encode_gui_window_content_review_source, encode_gui_window_content_scroll_presentation,
        encode_gui_window_content_search_matches, encode_gui_window_content_selection,
    };
    use crate::generated::golden::{GoldenValue, golden_decode};

    pub(crate) type Fields = Vec<(&'static str, GoldenValue)>;

    /// The golden value of a generated unit, by encoding `value` and decoding it with the unit's generated golden decoder.
    pub(crate) fn via_generated<T: ?Sized>(
        unit: &str,
        value: &T,
        encode: fn(&T, &mut Vec<u8>) -> Result<(), TooLarge>,
    ) -> GoldenValue {
        let mut out = Vec::new();
        encode(value, &mut out).unwrap_or_else(|_| panic!("{unit} does not encode"));
        match golden_decode(unit, &out) {
            Some(Ok((golden, _))) => golden,
            other => panic!("{unit} has no golden decoder: {other:?}"),
        }
    }

    fn int(value: impl Into<u64>) -> GoldenValue {
        GoldenValue::Int(value.into())
    }

    fn bytes(buffer: &RowBuffer, range: ByteRange) -> GoldenValue {
        GoldenValue::Bytes(buffer.get(range).expect("range inside its buffer").to_vec())
    }

    fn row_fields(buffer: &RowBuffer, row: &RowRef) -> Fields {
        let spans = (0..row.span_count)
            .map(|index| {
                let span = buffer.span(row, index).expect("span inside its buffer");
                GoldenValue::Map(vec![
                    ("StartCol", int(span.start_col)),
                    ("EndCol", int(span.end_col)),
                    ("FG", int(span.fg)),
                    ("BG", int(span.bg)),
                    ("Attrs", int(span.attrs)),
                    ("FontWeight", int(span.font_weight)),
                    ("FontID", int(span.font_id)),
                ])
            })
            .collect();
        let inline_objects = (0..row.inline_object_count)
            .map(|index| {
                let object = buffer
                    .inline_object(row, index)
                    .expect("inline object inside its buffer");
                GoldenValue::Map(vec![
                    ("StartCol", int(object.start_col)),
                    ("EndCol", int(object.end_col)),
                    ("Kind", int(object.kind)),
                    ("ObjectID", int(object.object_id)),
                    ("Label", bytes(buffer, object.label)),
                    (
                        "AccessibilityLabel",
                        bytes(buffer, object.accessibility_label),
                    ),
                ])
            })
            .collect();
        vec![
            ("RowType", int(row.row_type)),
            ("RowID", int(row.row_id)),
            ("BufLine", int(row.buf_line)),
            ("ContentHash", int(row.content_hash)),
            ("SourceLines", int(row.source_lines)),
            ("Text", bytes(buffer, row.text)),
            ("Spans", GoldenValue::List(spans)),
            ("InlineObjects", GoldenValue::List(inline_objects)),
        ]
    }

    fn entry(buffer: &RowBuffer, entry: &RowEntry) -> GoldenValue {
        match entry {
            RowEntry::Ref {
                row_id,
                content_hash,
            } => GoldenValue::Map(vec![
                ("EntryType", int(ENTRY_REF)),
                ("RowID", int(*row_id)),
                ("ContentHash", int(*content_hash)),
            ]),
            RowEntry::Full(row) => {
                let mut fields = vec![("EntryType", int(ENTRY_FULL))];
                fields.extend(row_fields(buffer, row));
                GoldenValue::Map(fields)
            }
        }
    }

    pub(crate) fn row_list(list: &RowList) -> GoldenValue {
        GoldenValue::List(
            list.rows
                .iter()
                .map(|row| GoldenValue::Map(row_fields(&list.buffer, row)))
                .collect(),
        )
    }

    pub(crate) fn row_entry_list(list: &RowEntryList) -> GoldenValue {
        GoldenValue::List(
            list.entries
                .iter()
                .map(|e| entry(&list.buffer, e))
                .collect(),
        )
    }

    pub(crate) fn row_splices(splices: &RowSplices) -> GoldenValue {
        let list = splices
            .splices
            .iter()
            .map(|splice| {
                let inserted = splices
                    .insert_entries(splice)
                    .expect("splice entries inside the list")
                    .iter()
                    .map(|e| entry(&splices.buffer, e))
                    .collect();
                GoldenValue::Map(vec![
                    ("StartIndex", int(splice.start_index)),
                    ("DeleteCount", int(splice.delete_count)),
                    ("InsertEntries", GoldenValue::List(inserted)),
                ])
            })
            .collect();
        GoldenValue::Map(vec![
            ("BaseRowCount", int(splices.base_row_count)),
            ("ResultRowCount", int(splices.result_row_count)),
            ("Splices", GoldenValue::List(list)),
        ])
    }

    /// Appends a field for every shared section the command carried.
    pub(crate) fn window_sections(sections: &WindowSections, fields: &mut Fields) {
        if let Some(v) = &sections.selection {
            fields.push((
                "Selection",
                via_generated(
                    "GuiWindowContentSelection",
                    v,
                    encode_gui_window_content_selection,
                ),
            ));
        }
        if let Some(v) = &sections.search_matches {
            fields.push((
                "SearchMatches",
                via_generated(
                    "GuiWindowContentSearchMatches",
                    v.as_slice(),
                    encode_gui_window_content_search_matches,
                ),
            ));
        }
        if let Some(v) = &sections.diagnostic_ranges {
            fields.push((
                "DiagnosticRanges",
                via_generated(
                    "GuiWindowContentDiagnosticRanges",
                    v.as_slice(),
                    encode_gui_window_content_diagnostic_ranges,
                ),
            ));
        }
        if let Some(v) = &sections.document_highlights {
            fields.push((
                "DocumentHighlights",
                via_generated(
                    "GuiWindowContentDocumentHighlights",
                    v.as_slice(),
                    encode_gui_window_content_document_highlights,
                ),
            ));
        }
        if let Some(v) = &sections.annotations {
            fields.push((
                "Annotations",
                via_generated(
                    "GuiWindowContentAnnotations",
                    v.as_slice(),
                    encode_gui_window_content_annotations,
                ),
            ));
        }
        if let Some(v) = &sections.geometry {
            fields.push((
                "Geometry",
                via_generated(
                    "GuiWindowContentGeometry",
                    v,
                    encode_gui_window_content_geometry,
                ),
            ));
        }
        if let Some(v) = &sections.cursorline {
            fields.push((
                "Cursorline",
                via_generated(
                    "GuiWindowContentCursorline",
                    v,
                    encode_gui_window_content_cursorline,
                ),
            ));
        }
        if let Some(v) = &sections.scroll_presentation {
            fields.push((
                "ScrollPresentation",
                via_generated(
                    "GuiWindowContentScrollPresentation",
                    v,
                    encode_gui_window_content_scroll_presentation,
                ),
            ));
        }
        if let Some(v) = &sections.accessibility {
            fields.push((
                "Accessibility",
                via_generated(
                    "GuiWindowContentAccessibility",
                    v,
                    encode_gui_window_content_accessibility,
                ),
            ));
        }
        if let Some(v) = &sections.hidden_rows {
            fields.push((
                "HiddenRows",
                via_generated(
                    "GuiWindowContentHiddenRows",
                    v.as_slice(),
                    encode_gui_window_content_hidden_rows,
                ),
            ));
        }
        if let Some(v) = &sections.file_identity {
            fields.push((
                "FileIdentity",
                via_generated(
                    "GuiWindowContentFileIdentity",
                    v,
                    encode_gui_window_content_file_identity,
                ),
            ));
        }
        if let Some(v) = &sections.file_icon {
            fields.push((
                "FileIcon",
                via_generated(
                    "GuiWindowContentFileIcon",
                    v,
                    encode_gui_window_content_file_icon,
                ),
            ));
        }
        if let Some(v) = &sections.review_source {
            fields.push((
                "ReviewSource",
                via_generated(
                    "GuiWindowContentReviewSource",
                    v,
                    encode_gui_window_content_review_source,
                ),
            ));
        }
        if let Some(v) = &sections.review_frame {
            fields.push((
                "ReviewFrame",
                via_generated(
                    "GuiWindowContentReviewFrame",
                    v,
                    encode_gui_window_content_review_frame,
                ),
            ));
        }
        if let Some(v) = &sections.minga_cursor {
            fields.push((
                "MingaCursor",
                via_generated(
                    "GuiWindowContentMingaCursor",
                    v,
                    encode_gui_window_content_minga_cursor,
                ),
            ));
        }
        if let Some(v) = &sections.minga_cursors {
            fields.push((
                "MingaCursors",
                via_generated(
                    "GuiWindowContentMingaCursors",
                    v.as_slice(),
                    encode_gui_window_content_minga_cursors,
                ),
            ));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::{write_string16, write_string32, write_u16, write_u32, write_u64};
    use crate::generated::command::{Command, decode_command};
    use crate::generated::opcodes::{
        GUI_WINDOW_CONTENT, GUI_WINDOW_ROWS_DELTA, GUI_WINDOW_VIEWPORT_DELTA,
    };
    use crate::hand::{gui_window_content, gui_window_rows_delta, gui_window_viewport_delta};
    use crate::test_support::{Json, base64_decode};

    /// Every `beam_to_frontend.json` fixture of the three row opcodes, as (name, opcode, payload), except the ones listed as not decoded yet.
    fn row_fixtures() -> Vec<(String, u8, Vec<u8>)> {
        let mut out = Vec::new();
        for fixture in crate::golden_tests::decoded_inbound_fixtures() {
            let opcode = fixture.get("opcode").and_then(Json::as_u64).unwrap() as u8;
            if [
                GUI_WINDOW_CONTENT,
                GUI_WINDOW_VIEWPORT_DELTA,
                GUI_WINDOW_ROWS_DELTA,
            ]
            .contains(&opcode)
            {
                let name = fixture.get("name").and_then(Json::as_str).unwrap();
                let payload =
                    base64_decode(fixture.get("payload").and_then(Json::as_str).unwrap()).unwrap();
                out.push((name.to_string(), opcode, payload));
            }
        }
        out
    }

    /// Runs the opcode's own decoder over `body`, the bytes after the opcode and any length prefix, and returns where it stopped.
    fn decode_body(opcode: u8, body: &[u8]) -> Result<usize, ErrorKind> {
        let mut cursor = Cursor::new(body);
        let result = match opcode {
            GUI_WINDOW_CONTENT => gui_window_content::decode(&mut cursor).map(|_| ()),
            GUI_WINDOW_VIEWPORT_DELTA => gui_window_viewport_delta::decode(&mut cursor).map(|_| ()),
            GUI_WINDOW_ROWS_DELTA => gui_window_rows_delta::decode(&mut cursor).map(|_| ()),
            _ => unreachable!(),
        };
        result.map(|()| cursor.pos)
    }

    fn body_start(opcode: u8) -> usize {
        if opcode == GUI_WINDOW_CONTENT { 5 } else { 1 }
    }

    #[test]
    fn every_cut_of_every_row_fixture_fails_in_the_decoder_without_panicking() {
        let fixtures = row_fixtures();
        assert_eq!(fixtures.len(), 15, "the row fixtures changed");
        for (name, opcode, payload) in fixtures {
            let body = &payload[body_start(opcode)..];
            assert_eq!(decode_body(opcode, body), Ok(body.len()), "{name} whole");
            // Each cut reaches the decoder itself: the cursor is the cut body, so no framing check runs first.
            for cut in 0..body.len() {
                match decode_body(opcode, &body[..cut]) {
                    Err(ErrorKind::NotDecodedYet) => panic!("{name} cut at {cut}: not decoded"),
                    Err(_) => {}
                    Ok(end) => panic!("{name} cut at {cut} decoded to {end}"),
                }
            }
            // The whole command, cut, also fails through the public entry point.
            for cut in 0..payload.len() {
                assert!(
                    decode_command(&payload[..cut], 0).is_err(),
                    "{name} command cut at {cut} decoded"
                );
            }
        }
    }

    fn full_row(out: &mut Vec<u8>, id: u64, text: &[u8], spans: u16, objects: &[&[u8]]) {
        out.push(0);
        write_u64(out, id);
        write_u32(out, 7);
        write_u32(out, 0xABCD);
        write_u32(out, 1);
        write_string32(out, text).unwrap();
        write_u16(out, spans);
        let mut index = 0;
        while index < spans {
            write_u16(out, index);
            write_u16(out, index + 1);
            out.extend_from_slice(&[1, 2, 3, 4, 5, 6, 0x1F, 7, index as u8]);
            index += 1;
        }
        write_u16(out, objects.len() as u16);
        for label in objects {
            write_u16(out, 2);
            write_u16(out, 4);
            out.push(1);
            write_u32(out, 9);
            write_string16(out, label).unwrap();
            write_string16(out, b"spoken").unwrap();
        }
    }

    /// One sectioned body: `section_count(1)`, then `id(1) + len(4) + payload` for each section.
    fn body(sections: &[(u8, Vec<u8>)]) -> Vec<u8> {
        let mut out = vec![sections.len() as u8];
        for (id, payload) in sections {
            out.push(*id);
            write_u32(&mut out, payload.len() as u32);
            out.extend_from_slice(payload);
        }
        out
    }

    #[test]
    fn rows_read_back_through_their_buffer() {
        let mut rows = Vec::new();
        write_u32(&mut rows, 2);
        full_row(&mut rows, 1, "λ ok".as_bytes(), 2, &[b"[img]"]);
        full_row(&mut rows, 2, &[0xFF, 0xFE], 0, &[]);
        let body = body(&[(0x02, rows)]);
        let mut cursor = Cursor::new(&body);
        let message = gui_window_content::decode(&mut cursor).unwrap();
        assert!(cursor.is_at_end());
        let list = message.rows.unwrap();
        let (first, second) = (list.rows[0], list.rows[1]);
        assert_eq!(list.buffer.text(&first), Some("λ ok".as_bytes()));
        // Text stays bytes: invalid UTF-8 is the model's to judge.
        assert_eq!(list.buffer.text(&second), Some(&[0xFF, 0xFE][..]));
        let span = list.buffer.span(&first, 1).unwrap();
        assert_eq!(
            (span.start_col, span.end_col, span.fg, span.bg),
            (1, 2, 0x010203, 0x040506)
        );
        assert_eq!((span.attrs, span.font_weight, span.font_id), (0x1F, 7, 1));
        assert_eq!(list.buffer.span(&first, 2), None);
        let object = list.buffer.inline_object(&first, 0).unwrap();
        assert_eq!(list.buffer.get(object.label), Some(&b"[img]"[..]));
        assert_eq!(
            list.buffer.get(object.accessibility_label),
            Some(&b"spoken"[..])
        );
        assert_eq!(list.buffer.inline_object(&second, 0), None);
        // A ref used with a buffer it did not come from reads nothing rather than panicking.
        let empty = RowBuffer::default();
        assert_eq!(empty.text(&first), None);
        assert_eq!(empty.span(&first, 0), None);
        assert_eq!(empty.inline_object(&first, 0), None);
    }

    #[test]
    fn a_decoded_row_outlives_its_packet_without_another_copy() {
        let mut rows = Vec::new();
        write_u32(&mut rows, 1);
        full_row(&mut rows, 1, b"kept", 1, &[]);
        let packet = body(&[(0x02, rows)]);
        let list = {
            let mut cursor = Cursor::new(&packet);
            gui_window_content::decode(&mut cursor)
                .unwrap()
                .rows
                .unwrap()
        };
        drop(packet);
        // Moving the buffer moves its one allocation; the refs still read it.
        let RowList { buffer, rows } = list;
        assert_eq!(buffer.text(&rows[0]), Some(&b"kept"[..]));
    }

    #[test]
    fn an_unknown_entry_tag_is_an_unknown_enum_value_at_the_tag() {
        let mut rows = Vec::new();
        write_u32(&mut rows, 1);
        rows.push(2);
        rows.extend_from_slice(&[0; 12]);
        let mut packet = vec![GUI_WINDOW_VIEWPORT_DELTA];
        packet.extend(body(&[(0x02, rows)]));
        let error = decode_command(&packet, 0).unwrap_err();
        assert_eq!(error.kind, ErrorKind::UnknownEnumValue);
        // opcode, section count, section id and length, row count: the tag is at byte 11.
        assert_eq!(error.offset, 11);
    }

    #[test]
    fn counts_larger_than_the_section_are_refused_before_allocating() {
        let mut huge_rows = Vec::new();
        write_u32(&mut huge_rows, u32::MAX);
        let mut cursor_body = body(&[(0x02, huge_rows)]);
        let mut cursor = Cursor::new(&cursor_body);
        assert_eq!(
            gui_window_content::decode(&mut cursor).unwrap_err(),
            ErrorKind::CountExceedsWindow
        );

        let mut splices = Vec::new();
        write_u32(&mut splices, 1);
        write_u32(&mut splices, 1);
        write_u32(&mut splices, u32::MAX);
        cursor_body = body(&[(0x0B, splices)]);
        let mut cursor = Cursor::new(&cursor_body);
        assert_eq!(
            gui_window_rows_delta::decode(&mut cursor).unwrap_err(),
            ErrorKind::CountExceedsWindow
        );

        let mut spans = Vec::new();
        write_u32(&mut spans, 1);
        full_row(&mut spans, 1, b"", 0, &[]);
        // Rewrite the row's span count, two bytes before its inline-object count.
        let at = spans.len() - 4;
        spans[at] = 0xFF;
        spans[at + 1] = 0xFF;
        cursor_body = body(&[(0x02, spans)]);
        let mut cursor = Cursor::new(&cursor_body);
        assert_eq!(
            gui_window_content::decode(&mut cursor).unwrap_err(),
            ErrorKind::CountExceedsWindow
        );
    }

    #[test]
    fn bytes_after_the_rows_in_their_section_are_trailing() {
        let mut rows = Vec::new();
        write_u32(&mut rows, 0);
        rows.push(0);
        let packet = body(&[(0x02, rows)]);
        let mut cursor = Cursor::new(&packet);
        assert_eq!(
            gui_window_content::decode(&mut cursor).unwrap_err(),
            ErrorKind::TrailingBytes
        );
        // The offset points at the stray byte, in the caller's coordinates.
        assert_eq!(cursor.pos, packet.len() - 1);
    }

    #[test]
    fn splices_group_their_entries_and_unknown_sections_are_skipped() {
        let mut splices = Vec::new();
        write_u32(&mut splices, 3);
        write_u32(&mut splices, 4);
        write_u32(&mut splices, 2);
        write_u32(&mut splices, 0);
        write_u32(&mut splices, 1);
        write_u32(&mut splices, 2);
        splices.push(0);
        write_u64(&mut splices, 5);
        write_u32(&mut splices, 6);
        splices.push(1);
        full_row(&mut splices, 8, b"new", 0, &[]);
        write_u32(&mut splices, 2);
        write_u32(&mut splices, 0);
        write_u32(&mut splices, 0);
        let mut packet = vec![GUI_WINDOW_ROWS_DELTA];
        packet.extend(body(&[(0x0B, splices), (0x7F, vec![1, 2, 3])]));
        let (command, end) = decode_command(&packet, 0).unwrap();
        assert_eq!(end, packet.len());
        let Command::GuiWindowRowsDelta(message) = command else {
            panic!("wrong command")
        };
        let splices = message.row_splices.unwrap();
        assert_eq!((splices.base_row_count, splices.result_row_count), (3, 4));
        let first = splices.insert_entries(&splices.splices[0]).unwrap();
        assert_eq!(
            first[0],
            RowEntry::Ref {
                row_id: 5,
                content_hash: 6
            }
        );
        let RowEntry::Full(row) = first[1] else {
            panic!("expected a full row")
        };
        assert_eq!(splices.buffer.text(&row), Some(&b"new"[..]));
        assert_eq!(splices.insert_entries(&splices.splices[1]), Some(&[][..]));
    }
}
