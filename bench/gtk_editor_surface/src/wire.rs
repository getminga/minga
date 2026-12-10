//! Decodes the rows of one `gui_window_content` (0x80) keyframe two ways, for the decode comparison in #5398.
//!
//! The wire format is `docs/GUI_PROTOCOL.md` section "0x80 — gui_window_content": `opcode(1) + payload_len(4) + section_count(1)`, then sections of `id(1) + len(4) + payload`. Section 0x02 holds `row_count(4)` and the rows. All integers are big-endian.
//!
//! * [`decode_copied`] copies every row: its text into a `String`, its spans and inline objects into `Vec`s, the row into an `Arc<Row>` pushed onto an `imbl::Vector`, and then inserts each row id into the index.
//! * [`decode_borrowed`] keeps the packet as one shared buffer and makes one pass over it. Each row becomes a small fixed-size [`RowRef`] of offsets into that buffer, and its id goes into the index in the same pass. Text and spans are read through the buffer when a row is drawn.
//!
//! Both validate the same things: section and row bounds, UTF-8 of every row's text (invalid text becomes an empty row, as on macOS), one leading byte order mark dropped, and unique row ids.

use std::sync::Arc;

const OP_WINDOW_CONTENT: u8 = 0x80;
const SECTION_ROWS: u8 = 0x02;
const SPAN_BYTES: usize = 13;
const ROW_FIXED_BYTES: usize = 1 + 8 + 4 + 4 + 4 + 4;
const BOM: &[u8] = b"\xEF\xBB\xBF";

/// Why a keyframe could not be decoded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    NotWindowContent,
    Truncated(&'static str),
    NoRowsSection,
    DuplicateRowId(u64),
}

/// One highlight span, in display columns.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Span {
    pub start_col: u16,
    pub end_col: u16,
    pub fg: u32,
    pub bg: u32,
    pub attrs: u8,
    pub font_weight: u8,
    pub font_id: u8,
}

/// An inline object a row draws in place of its text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InlineObject {
    pub start_col: u16,
    pub end_col: u16,
    pub kind: u8,
    pub object_id: u32,
    pub label: String,
    pub accessibility_label: String,
}

/// A row that owns its text and spans.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub row_type: u8,
    pub row_id: u64,
    pub buf_line: u32,
    pub content_hash: u32,
    pub source_lines: u32,
    pub text: String,
    pub spans: Vec<Span>,
    pub inline_objects: Vec<InlineObject>,
}

/// The row id index both stores keep: row id to position in the store.
pub type RowIndex = imbl::HashMap<u64, u32>;

/// A store of copied rows, the shape the Developer Notes of #5398 name.
pub struct CopiedStore {
    pub rows: imbl::Vector<Arc<Row>>,
    pub index: RowIndex,
}

/// A row read through the shared packet buffer: fixed size, no allocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RowRef {
    pub row_id: u64,
    pub buf_line: u32,
    pub content_hash: u32,
    pub source_lines: u32,
    pub text_start: u32,
    pub text_len: u32,
    pub spans_start: u32,
    pub span_count: u16,
    pub inline_object_count: u16,
    pub row_type: u8,
}

/// A store whose rows point into one shared keyframe buffer.
pub struct BorrowedStore {
    pub bytes: Arc<Vec<u8>>,
    pub rows: imbl::Vector<RowRef>,
    pub index: RowIndex,
}

impl BorrowedStore {
    /// The row's text. The decoder validated it, so this does not check again.
    pub fn text(&self, row: &RowRef) -> &str {
        let start = row.text_start as usize;
        let bytes = &self.bytes[start..start + row.text_len as usize];
        // SAFETY: `decode_borrowed` ran `std::str::from_utf8` over exactly this range and stored an empty range when it failed.
        unsafe { std::str::from_utf8_unchecked(bytes) }
    }

    /// The row's spans, read from the buffer on demand.
    pub fn spans<'a>(&'a self, row: &RowRef) -> impl Iterator<Item = Span> + 'a {
        let start = row.spans_start as usize;
        let bytes = &self.bytes[start..start + row.span_count as usize * SPAN_BYTES];
        bytes.as_chunks::<SPAN_BYTES>().0.iter().map(read_span)
    }
}

/// Copies every row into owned values, then builds the index row by row.
pub fn decode_copied(command: &[u8]) -> Result<CopiedStore, DecodeError> {
    let (mut cursor, row_count) = rows_section(command)?;
    let mut rows = imbl::Vector::new();

    for _ in 0..row_count {
        let fixed = cursor.take(ROW_FIXED_BYTES, "row header")?;
        let row_type = fixed[0];
        let row_id = be_u64(&fixed[1..9]);
        let buf_line = be_u32(&fixed[9..13]);
        let content_hash = be_u32(&fixed[13..17]);
        let source_lines = be_u32(&fixed[17..21]);
        let text_len = be_u32(&fixed[21..25]) as usize;
        let text = owned_text(cursor.take(text_len, "row text")?);
        let span_count = cursor.u16("span count")? as usize;
        let spans = cursor
            .take(span_count * SPAN_BYTES, "spans")?
            .as_chunks::<SPAN_BYTES>()
            .0
            .iter()
            .map(read_span)
            .collect();
        let inline_count = cursor.u16("inline object count")? as usize;
        let mut inline_objects = Vec::with_capacity(inline_count);
        for _ in 0..inline_count {
            inline_objects.push(read_inline_object(&mut cursor)?);
        }

        rows.push_back(Arc::new(Row {
            row_type,
            row_id,
            buf_line,
            content_hash,
            source_lines,
            text,
            spans,
            inline_objects,
        }));
    }

    let mut index = RowIndex::new();
    for (position, row) in rows.iter().enumerate() {
        if index.insert(row.row_id, position as u32).is_some() {
            return Err(DecodeError::DuplicateRowId(row.row_id));
        }
    }

    Ok(CopiedStore { rows, index })
}

/// Reads every row through one shared buffer and builds the index in the same pass.
pub fn decode_borrowed(bytes: Arc<Vec<u8>>) -> Result<BorrowedStore, DecodeError> {
    let (mut cursor, row_count) = rows_section(&bytes)?;
    let mut rows = imbl::Vector::new();
    let mut index = RowIndex::new();

    for position in 0..row_count {
        let fixed = cursor.take(ROW_FIXED_BYTES, "row header")?;
        let row_type = fixed[0];
        let row_id = be_u64(&fixed[1..9]);
        let buf_line = be_u32(&fixed[9..13]);
        let content_hash = be_u32(&fixed[13..17]);
        let source_lines = be_u32(&fixed[17..21]);
        let text_len = be_u32(&fixed[21..25]) as usize;
        let text_offset = cursor.offset;
        let text = cursor.take(text_len, "row text")?;
        let (text_start, text_len) = match std::str::from_utf8(text) {
            Ok(_) if text.starts_with(BOM) => (text_offset + BOM.len(), text_len - BOM.len()),
            Ok(_) => (text_offset, text_len),
            Err(_) => (text_offset, 0),
        };
        let span_count = cursor.u16("span count")?;
        let spans_start = cursor.offset;
        cursor.take(span_count as usize * SPAN_BYTES, "spans")?;
        let inline_object_count = cursor.u16("inline object count")?;
        for _ in 0..inline_object_count {
            skip_inline_object(&mut cursor)?;
        }

        if index.insert(row_id, position).is_some() {
            return Err(DecodeError::DuplicateRowId(row_id));
        }

        rows.push_back(RowRef {
            row_id,
            buf_line,
            content_hash,
            source_lines,
            text_start: text_start as u32,
            text_len: text_len as u32,
            spans_start: spans_start as u32,
            span_count,
            inline_object_count,
            row_type,
        });
    }

    Ok(BorrowedStore { bytes, rows, index })
}

/// Finds section 0x02 and returns a cursor just after its row count.
fn rows_section(command: &[u8]) -> Result<(Cursor<'_>, u32), DecodeError> {
    let mut cursor = Cursor {
        bytes: command,
        offset: 0,
        end: command.len(),
    };
    if cursor.u8("opcode")? != OP_WINDOW_CONTENT {
        return Err(DecodeError::NotWindowContent);
    }
    let payload_len = cursor.u32("payload length")? as usize;
    if command.len() < 5 + payload_len {
        return Err(DecodeError::Truncated("payload"));
    }
    cursor.end = 5 + payload_len;
    let sections = cursor.u8("section count")?;

    for _ in 0..sections {
        let id = cursor.u8("section id")?;
        let len = cursor.u32("section length")? as usize;
        let start = cursor.offset;
        cursor.take(len, "section")?;
        if id == SECTION_ROWS {
            let mut rows = Cursor {
                bytes: command,
                offset: start,
                end: start + len,
            };
            let row_count = rows.u32("row count")?;
            return Ok((rows, row_count));
        }
    }

    Err(DecodeError::NoRowsSection)
}

fn owned_text(bytes: &[u8]) -> String {
    match std::str::from_utf8(bytes) {
        Ok(text) => text.strip_prefix('\u{FEFF}').unwrap_or(text).to_owned(),
        Err(_) => String::new(),
    }
}

fn read_span(bytes: &[u8; SPAN_BYTES]) -> Span {
    Span {
        start_col: be_u16(&bytes[0..2]),
        end_col: be_u16(&bytes[2..4]),
        fg: be_u24(&bytes[4..7]),
        bg: be_u24(&bytes[7..10]),
        attrs: bytes[10],
        font_weight: bytes[11],
        font_id: bytes[12],
    }
}

fn read_inline_object(cursor: &mut Cursor<'_>) -> Result<InlineObject, DecodeError> {
    let fixed = cursor.take(9, "inline object")?;
    let label_len = cursor.u16("inline label length")? as usize;
    let label = owned_text(cursor.take(label_len, "inline label")?);
    let accessibility_len = cursor.u16("inline accessibility length")? as usize;
    let accessibility_label = owned_text(cursor.take(accessibility_len, "inline accessibility")?);
    Ok(InlineObject {
        start_col: be_u16(&fixed[0..2]),
        end_col: be_u16(&fixed[2..4]),
        kind: fixed[4],
        object_id: be_u32(&fixed[5..9]),
        label,
        accessibility_label,
    })
}

fn skip_inline_object(cursor: &mut Cursor<'_>) -> Result<(), DecodeError> {
    cursor.take(9, "inline object")?;
    let label_len = cursor.u16("inline label length")? as usize;
    cursor.take(label_len, "inline label")?;
    let accessibility_len = cursor.u16("inline accessibility length")? as usize;
    cursor.take(accessibility_len, "inline accessibility")?;
    Ok(())
}

struct Cursor<'a> {
    bytes: &'a [u8],
    offset: usize,
    end: usize,
}

impl<'a> Cursor<'a> {
    fn take(&mut self, len: usize, what: &'static str) -> Result<&'a [u8], DecodeError> {
        let end = self
            .offset
            .checked_add(len)
            .ok_or(DecodeError::Truncated(what))?;
        if end > self.end {
            return Err(DecodeError::Truncated(what));
        }
        let slice = &self.bytes[self.offset..end];
        self.offset = end;
        Ok(slice)
    }

    fn u8(&mut self, what: &'static str) -> Result<u8, DecodeError> {
        Ok(self.take(1, what)?[0])
    }

    fn u16(&mut self, what: &'static str) -> Result<u16, DecodeError> {
        Ok(be_u16(self.take(2, what)?))
    }

    fn u32(&mut self, what: &'static str) -> Result<u32, DecodeError> {
        Ok(be_u32(self.take(4, what)?))
    }
}

fn be_u16(bytes: &[u8]) -> u16 {
    u16::from_be_bytes([bytes[0], bytes[1]])
}

fn be_u24(bytes: &[u8]) -> u32 {
    u32::from_be_bytes([0, bytes[0], bytes[1], bytes[2]])
}

fn be_u32(bytes: &[u8]) -> u32 {
    u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

fn be_u64(bytes: &[u8]) -> u64 {
    let mut word = [0; 8];
    word.copy_from_slice(&bytes[..8]);
    u64::from_be_bytes(word)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_row(out: &mut Vec<u8>, id: u64, text: &[u8], spans: &[[u8; SPAN_BYTES]]) {
        out.push(0);
        out.extend_from_slice(&id.to_be_bytes());
        out.extend_from_slice(&(id as u32).to_be_bytes());
        out.extend_from_slice(&7u32.to_be_bytes());
        out.extend_from_slice(&1u32.to_be_bytes());
        out.extend_from_slice(&(text.len() as u32).to_be_bytes());
        out.extend_from_slice(text);
        out.extend_from_slice(&(spans.len() as u16).to_be_bytes());
        for span in spans {
            out.extend_from_slice(span);
        }
        out.extend_from_slice(&0u16.to_be_bytes());
    }

    fn keyframe(rows: &[(u64, &[u8])]) -> Vec<u8> {
        let span = [0, 1, 0, 4, 0xAA, 0xBB, 0xCC, 0, 0, 0, 1, 0, 0];
        let mut section = (rows.len() as u32).to_be_bytes().to_vec();
        for (id, text) in rows {
            encode_row(&mut section, *id, text, &[span]);
        }
        let header = [0x01, 0, 0, 0, 1, 0x00];
        let mut payload = vec![2];
        payload.extend_from_slice(&header);
        payload.push(SECTION_ROWS);
        payload.extend_from_slice(&(section.len() as u32).to_be_bytes());
        payload.extend_from_slice(&section);
        let mut command = vec![OP_WINDOW_CONTENT];
        command.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        command.extend_from_slice(&payload);
        command
    }

    #[test]
    fn both_decoders_read_the_same_rows() {
        let command = keyframe(&[
            (1, b"def a"),
            (2, b"\xEF\xBB\xBFbom"),
            (3, b"bad \xFF"),
            (4, "é漢".as_bytes()),
        ]);
        let copied = decode_copied(&command).unwrap();
        let borrowed = decode_borrowed(Arc::new(command)).unwrap();
        let texts: Vec<_> = copied.rows.iter().map(|row| row.text.clone()).collect();
        assert_eq!(texts, ["def a", "bom", "", "é漢"]);
        for (owned, reference) in copied.rows.iter().zip(borrowed.rows.iter()) {
            assert_eq!(owned.row_id, reference.row_id);
            assert_eq!(owned.text, borrowed.text(reference));
            assert_eq!(owned.spans, borrowed.spans(reference).collect::<Vec<_>>());
        }
        assert_eq!(copied.index, borrowed.index);
        assert_eq!(borrowed.index.get(&3), Some(&2));
    }

    #[test]
    fn duplicate_ids_and_truncation_are_rejected() {
        let command = keyframe(&[(1, b"a"), (1, b"b")]);
        assert_eq!(
            decode_copied(&command).err(),
            Some(DecodeError::DuplicateRowId(1))
        );
        assert_eq!(
            decode_borrowed(Arc::new(command.clone())).err(),
            Some(DecodeError::DuplicateRowId(1))
        );
        let short = command[..command.len() - 3].to_vec();
        assert!(matches!(
            decode_copied(&short),
            Err(DecodeError::Truncated(_))
        ));
        assert!(matches!(
            decode_borrowed(Arc::new(short)),
            Err(DecodeError::Truncated(_))
        ));
    }
}
