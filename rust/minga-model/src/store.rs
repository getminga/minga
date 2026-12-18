//! A window's rows: a persistent `imbl::Vector` in store order, and a persistent `imbl` hash map from row id to row for resolving refs.
//!
//! Both share every node a change does not touch, so a delta that splices a few rows into a 100,000-row window copies a few chunks and a few map paths, not the window.
//!
//! Beside the rows the store keeps a line index (`line_index`): each row's source-line count in a persistent B-tree with per-node sums, which the same splice cuts and joins as the rows, so the lines before any row and the row that holds any line are found in time logarithmic in the row count, and a snapshot still shares everything.
//!
//! **Retention rule.** A committed row owns its own text, spans and inline objects, copied out of the frame's `RowBuffer` when the frame is applied. Nothing in the committed model holds a `RowBuffer` or any other part of a packet, so a row keeps alive only its own bytes, and a packet's buffer is freed with the decoded frame as soon as the frame has been applied or rejected. A row that later deltas keep by ref is shared, not copied: they hold the same `Arc<RowContent>`.

use std::hash::{BuildHasherDefault, Hasher};
use std::sync::Arc;

use imbl::shared_ptr::DefaultSharedPtr;
use imbl::{GenericHashMap, Vector};
use minga_wire::generated::messages::Span;
use minga_wire::hand::window_rows::{RowBuffer, RowEntry, RowRef, RowSplices};

use crate::pure::anchor::{LineCounts, LinePosition, ResolvedAnchor, resolve_anchor};
use crate::pure::rows::{SpliceShape, StoreMode, continuation_is_misplaced, row_fits, splices_fit};
use crate::pure::seq::{Seq, splice};
use crate::pure::text::text_or_empty;

mod line_index;

use line_index::LineIndex;

impl<T: Clone> Seq for Vector<T> {
    fn length(&self) -> usize {
        self.len()
    }

    fn split_tail(&mut self, at: usize) -> Vector<T> {
        self.split_off(at)
    }

    fn join(&mut self, other: Vector<T>) {
        self.append(other)
    }

    fn overwrite(&mut self, at: usize, from: Vector<T>) -> Vector<T> {
        let mut replaced = Vector::new();
        for (offset, item) in from.into_iter().enumerate() {
            replaced.push_back(self.set(at + offset, item));
        }
        replaced
    }
}

/// One inline object of a row, with checked labels, kept as sent.
///
/// A surface must skip an object whose kind it does not know, or whose `start_col` is not before its `end_col`, and draw the row text under it instead, as macOS does when it decodes the row (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Editor.swift` line 1244). Its label is still in the row text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InlineObject {
    pub start_col: u16,
    pub end_col: u16,
    /// The wire byte, as sent; see the type's note on kinds a surface does not know.
    pub kind: u8,
    pub object_id: u32,
    pub label: Box<str>,
    pub accessibility_label: Box<str>,
}

/// What a row shows: its text, its highlight spans and its inline objects, owned by the row.
#[derive(Debug, PartialEq, Eq)]
pub struct RowContent {
    text: Box<str>,
    spans: Box<[Span]>,
    inline_objects: Box<[InlineObject]>,
}

impl RowContent {
    /// The row's text: UTF-8, without a leading byte order mark, and empty when the bytes sent were not UTF-8 (`crate::pure::text`).
    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn spans(&self) -> &[Span] {
        &self.spans
    }

    pub fn inline_objects(&self) -> &[InlineObject] {
        &self.inline_objects
    }
}

/// One committed row. Cloning it shares its content.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Row {
    row_type: u8,
    row_id: u64,
    buf_line: u32,
    content_hash: u32,
    source_lines: u32,
    content: Arc<RowContent>,
}

impl Row {
    /// 0 normal, 1 fold start, 2 virtual line, 3 block decoration, 4 wrap continuation.
    pub fn row_type(&self) -> u8 {
        self.row_type
    }

    pub fn row_id(&self) -> u64 {
        self.row_id
    }

    /// The buffer line the row was sent with. In a windowed store this is the row's line. In a resident store it is stale once rows above it change; the row's line there is the sum of the source-line counts before it (`crate::window::Window::anchor` gives a starting point).
    pub fn sent_buf_line(&self) -> u32 {
        self.buf_line
    }

    pub fn content_hash(&self) -> u32 {
        self.content_hash
    }

    pub fn source_lines(&self) -> u32 {
        self.source_lines
    }

    pub fn content(&self) -> &RowContent {
        &self.content
    }

    pub fn text(&self) -> &str {
        &self.content.text
    }

    pub fn spans(&self) -> &[Span] {
        &self.content.spans
    }

    pub fn inline_objects(&self) -> &[InlineObject] {
        &self.content.inline_objects
    }

    /// Whether any span names a font other than the primary font 0.
    pub(crate) fn uses_registered_fonts(&self) -> bool {
        self.content.spans.iter().any(|span| span.font_id != 0)
    }

    /// Whether two rows share one content allocation. Tests use it to show a ref keeps a row without copying it.
    pub fn shares_content_with(&self, other: &Row) -> bool {
        Arc::ptr_eq(&self.content, &other.content)
    }
}

/// A row with no spans or inline objects, for tests that build a store directly.
#[cfg(test)]
pub(crate) fn test_row(row_id: u64, row_type: u8, source_lines: u32, text: &str) -> Row {
    Row {
        row_type,
        row_id,
        buf_line: 0,
        content_hash: 0,
        source_lines,
        content: Arc::new(RowContent {
            text: text.into(),
            spans: Box::new([]),
            inline_objects: Box::new([]),
        }),
    }
}

/// Copies one decoded row out of its buffer, checking its text once. `None` when the row does not belong to `buffer`, which the wire crate's decoders never produce.
pub fn row_from_wire(buffer: &RowBuffer, row: &RowRef) -> Option<Row> {
    let text = text_or_empty(buffer.text(row)?);
    let mut spans = Vec::with_capacity(row.span_count as usize);
    for index in 0..row.span_count {
        spans.push(buffer.span(row, index)?);
    }
    let mut inline_objects = Vec::with_capacity(row.inline_object_count as usize);
    for index in 0..row.inline_object_count {
        let object = buffer.inline_object(row, index)?;
        inline_objects.push(InlineObject {
            start_col: object.start_col,
            end_col: object.end_col,
            kind: object.kind,
            object_id: object.object_id,
            label: text_or_empty(buffer.get(object.label)?).into(),
            accessibility_label: text_or_empty(buffer.get(object.accessibility_label)?).into(),
        });
    }
    Some(Row {
        row_type: row.row_type,
        row_id: row.row_id,
        buf_line: row.buf_line,
        content_hash: row.content_hash,
        source_lines: row.source_lines,
        content: Arc::new(RowContent {
            text: text.into(),
            spans: spans.into_boxed_slice(),
            inline_objects: inline_objects.into_boxed_slice(),
        }),
    })
}

/// Hashes a row id for the index. Row ids are the BEAM's counters, so the hash only has to spread their bits; this is the SplitMix64 finaliser, which costs a few cycles where the standard SipHash costs tens. The perf trial (#5398) found building this index was most of a keyframe's time.
#[derive(Clone, Copy, Debug, Default)]
pub struct RowIdHasher(u64);

impl Hasher for RowIdHasher {
    fn finish(&self) -> u64 {
        let mut x = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        x ^ (x >> 31)
    }

    fn write(&mut self, bytes: &[u8]) {
        for byte in bytes {
            self.0 = self.0.rotate_left(8) ^ u64::from(*byte);
        }
    }

    fn write_u64(&mut self, value: u64) {
        self.0 = value;
    }
}

/// The row index: row id to row.
pub type RowIndex = GenericHashMap<u64, Row, BuildHasherDefault<RowIdHasher>, DefaultSharedPtr>;

/// Why rows could not be built for a command.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowsError {
    /// A ref named a row the base does not hold, or holds with another content hash.
    MissingRef,
    /// Anything else: the rows or splices do not make a valid store.
    Invalid,
}

/// The rows of one window and what the frame checks need to know about them without walking them.
#[derive(Clone, Debug, Default)]
pub struct RowStore {
    rows: Vector<Row>,
    index: RowIndex,
    /// Each row's source-line count, in the same order as `rows`, with the sums that answer line queries. Only `splice` and `build` write it, together with `rows`.
    lines: LineIndex,
    /// How many wrap continuations are first or follow a virtual line or a block decoration, which a resident store may not leave committed.
    misplaced_continuations: u64,
}

/// The rows and their line index as one sequence, so the store's one `splice` cuts and joins both in the same steps.
struct Spliced {
    rows: Vector<Row>,
    lines: LineIndex,
}

impl Spliced {
    fn new(rows: Vec<Row>) -> Spliced {
        Spliced {
            lines: LineIndex::from_counts(rows.iter().map(|row| row.source_lines)),
            rows: Vector::from(rows),
        }
    }
}

impl Seq for Spliced {
    fn length(&self) -> usize {
        self.rows.len()
    }

    fn split_tail(&mut self, at: usize) -> Spliced {
        Spliced {
            rows: self.rows.split_tail(at),
            lines: self.lines.split_tail(at),
        }
    }

    fn join(&mut self, other: Spliced) {
        self.rows.join(other.rows);
        self.lines.join(other.lines);
    }

    fn overwrite(&mut self, at: usize, from: Spliced) -> Spliced {
        Spliced {
            rows: self.rows.overwrite(at, from.rows),
            lines: self.lines.overwrite(at, from.lines),
        }
    }
}

/// What a splice moved: the rows and source lines it deleted and inserted, and the last text line before and after it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Moved {
    pub start: u64,
    pub deleted: u64,
    pub inserted: u64,
    pub deleted_lines: u64,
    pub inserted_lines: u64,
    pub old_last_text_line: u32,
    pub new_last_text_line: u32,
}

fn resident_store_last_text_line(store: &RowStore) -> u32 {
    let total = store.line_total();
    if total <= 1 {
        return 0;
    }
    let last = u32::try_from(total - 1).unwrap_or(u32::MAX);
    let mut idx = store.len();
    while idx > 0 {
        idx -= 1;
        if let Some(row) = store.row(idx)
            && row.source_lines > 0
        {
            return if row.text().is_empty() {
                last.saturating_sub(1)
            } else {
                last
            };
        }
    }
    last
}

impl LineCounts for Vector<Row> {
    fn row_count(&self) -> u64 {
        self.len() as u64
    }

    fn source_lines_at(&self, index: u64) -> u32 {
        self[index as usize].source_lines
    }
}

impl RowStore {
    /// Every row, hidden rows included, in store order.
    pub fn rows(&self) -> &Vector<Row> {
        &self.rows
    }

    pub fn len(&self) -> usize {
        self.rows.len()
    }

    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }

    /// The row at store index `index`.
    pub fn row(&self, index: usize) -> Option<&Row> {
        self.rows.get(index)
    }

    /// The row with this id.
    pub fn row_by_id(&self, row_id: u64) -> Option<&Row> {
        self.index.get(&row_id)
    }

    /// The sum of every row's source-line count.
    pub fn line_total(&self) -> u64 {
        self.lines.line_total()
    }

    /// The number of source lines in the rows before store index `index`, or the line total for an index at or past the end. Logarithmic in the row count.
    pub fn lines_before(&self, index: u64) -> u64 {
        self.lines.lines_before(index)
    }

    /// The counting row whose lines include source line `line`, with the number of lines before it, or `None` when the store holds no more than `line` lines. This is the row that starts the line's group (`crate::pure::anchor::group_of_line`). Logarithmic in the row count.
    pub fn group_of_line(&self, line: u64) -> Option<LinePosition> {
        self.lines.group_of_line(line)
    }

    /// The row a resident anchor (`line`, `offset`) names, as `crate::pure::anchor::resolve_anchor` finds it, starting from the exact position of the line's group so it walks no rows before it. Logarithmic in the row count, plus the rows of the line's group up to `offset`.
    pub fn resolve_anchor(&self, line: u32, offset: u32) -> Option<ResolvedAnchor> {
        let hint = self.group_of_line(u64::from(line))?;
        resolve_anchor(&self.rows, hint, line, offset)
    }

    pub(crate) fn misplaced_continuations(&self) -> u64 {
        self.misplaced_continuations
    }

    /// Builds a store from whole rows in one pass, checking each as it goes: it fits `mode`, its id is new, and in a windowed store its buffer line does not go down.
    pub fn build(
        rows: impl IntoIterator<Item = Row>,
        mode: StoreMode,
    ) -> Result<RowStore, RowsError> {
        let mut store = RowStore::default();
        let mut previous: Option<(u8, u32)> = None;
        for row in rows {
            if !row_fits(row.row_type, row.source_lines, mode) {
                return Err(RowsError::Invalid);
            }
            if mode == StoreMode::Windowed
                && previous.is_some_and(|(_, buf_line)| buf_line > row.buf_line)
            {
                return Err(RowsError::Invalid);
            }
            if continuation_is_misplaced(previous.map(|(row_type, _)| row_type), row.row_type) {
                store.misplaced_continuations += 1;
            }
            previous = Some((row.row_type, row.buf_line));
            if store.index.insert(row.row_id, row.clone()).is_some() {
                return Err(RowsError::Invalid);
            }
            store.rows.push_back(row);
        }
        store.lines = LineIndex::from_counts(store.rows.iter().map(|row| row.source_lines));
        Ok(store)
    }

    /// Resolves one entry against this store: a ref must name a held row with the same content hash, and is the held row itself; a full row is copied out of `buffer`.
    pub fn resolve(&self, buffer: &RowBuffer, entry: &RowEntry) -> Result<Row, RowsError> {
        match entry {
            RowEntry::Ref {
                row_id,
                content_hash,
            } => match self.index.get(row_id) {
                Some(row) if row.content_hash == *content_hash => Ok(row.clone()),
                _ => Err(RowsError::MissingRef),
            },
            RowEntry::Full(row) => row_from_wire(buffer, row).ok_or(RowsError::Invalid),
        }
    }

    /// The rows of a complete snapshot, every entry resolved against this store, in order. Every entry is resolved before any row is checked, so a missing ref is reported before a fault in the rows.
    pub fn resolve_all(
        &self,
        buffer: &RowBuffer,
        entries: &[RowEntry],
    ) -> Result<Vec<Row>, RowsError> {
        let mut rows = Vec::with_capacity(entries.len());
        for entry in entries {
            rows.push(self.resolve(buffer, entry)?);
        }
        Ok(rows)
    }

    /// Applies the splices of `gui_window_rows_delta` section 0x0B and returns the new store and what each splice moved.
    ///
    /// In the reference's order (`rust/reference/src/rows.rs`, `apply_splices`): each splice's entries are found and resolved against this store, in splice order; then the list must fit (`crate::pure::rows::splices_fit`); then the splices are applied one after another, each in the coordinates the ones before it left, which is the same as applying them all in base coordinates because they are ordered and apart. Only the rows a splice touches are read: the index loses the deleted ids and gains the inserted ones, the line index is cut and joined with the rows in the same `splice`, the count of misplaced continuations changes by what the splice removed and added, and a windowed store checks its buffer lines only where inserted rows meet their neighbours.
    pub fn splice(
        &self,
        splices: &RowSplices,
        mode: StoreMode,
    ) -> Result<(RowStore, Vec<Moved>), RowsError> {
        let mut inserted: Vec<Vec<Row>> = Vec::with_capacity(splices.splices.len());
        let mut shapes: Vec<SpliceShape> = Vec::with_capacity(splices.splices.len());
        for wire in &splices.splices {
            let entries = splices.insert_entries(wire).ok_or(RowsError::Invalid)?;
            let rows = self.resolve_all(&splices.buffer, entries)?;
            shapes.push(SpliceShape {
                start: wire.start_index,
                delete: wire.delete_count,
                insert: rows.len() as u64,
            });
            inserted.push(rows);
        }
        if !splices_fit(
            self.rows.len() as u64,
            splices.base_row_count,
            splices.result_row_count,
            &shapes,
        ) {
            return Err(RowsError::Invalid);
        }
        for rows in &inserted {
            for row in rows {
                if !row_fits(row.row_type, row.source_lines, mode) {
                    return Err(RowsError::Invalid);
                }
            }
        }

        // The index first loses every deleted id, then gains every inserted one, so a ref may name a row another splice deletes and a repeated id is caught whichever splice brought it.
        let mut index = self.index.clone();
        for shape in &shapes {
            let start = shape.start as usize;
            for row in self.rows.skip(start).take(shape.delete as usize).iter() {
                index.remove(&row.row_id);
            }
        }
        for rows in &inserted {
            for row in rows {
                if index.insert(row.row_id, row.clone()).is_some() {
                    return Err(RowsError::Invalid);
                }
            }
        }

        let mut store = RowStore {
            rows: self.rows.clone(),
            index,
            lines: self.lines.clone(),
            misplaced_continuations: self.misplaced_continuations,
        };
        let mut moved = Vec::with_capacity(shapes.len());
        let mut offset: i64 = 0;
        for (shape, rows) in shapes.iter().zip(inserted) {
            let start = (i64::from(shape.start) + offset) as usize;
            let deleted = shape.delete as usize;
            let count = rows.len();
            let old_last_text_line = if mode == StoreMode::Windowed {
                0
            } else {
                resident_store_last_text_line(&store)
            };
            let misplaced_before = store.misplaced_in(start, start + deleted);
            let inserted = Spliced::new(rows);
            let inserted_lines = inserted.lines.line_total();
            let current = Spliced {
                rows: std::mem::take(&mut store.rows),
                lines: std::mem::take(&mut store.lines),
            };
            let (spliced, removed) =
                splice(current, start, deleted, inserted).ok_or(RowsError::Invalid)?;
            store.rows = spliced.rows;
            store.lines = spliced.lines;
            let deleted_lines = removed.lines.line_total();
            store.misplaced_continuations = store.misplaced_continuations - misplaced_before
                + store.misplaced_in(start, start + count);
            let new_last_text_line = if mode == StoreMode::Windowed {
                0
            } else {
                resident_store_last_text_line(&store)
            };
            moved.push(Moved {
                start: start as u64,
                deleted: deleted as u64,
                inserted: count as u64,
                deleted_lines,
                inserted_lines,
                old_last_text_line,
                new_last_text_line,
            });
            offset += count as i64 - deleted as i64;
        }
        if mode == StoreMode::Windowed {
            for step in &moved {
                if !store
                    .lines_ascend_around(step.start as usize, (step.start + step.inserted) as usize)
                {
                    return Err(RowsError::Invalid);
                }
            }
        }
        Ok((store, moved))
    }

    /// How many rows in `first..=last` are misplaced wrap continuations.
    fn misplaced_in(&self, first: usize, last: usize) -> u64 {
        let mut count = 0;
        let end = last.min(self.rows.len().saturating_sub(1));
        let mut index = first;
        while index <= end && index < self.rows.len() {
            let previous = if index == 0 {
                None
            } else {
                Some(self.rows[index - 1].row_type)
            };
            if continuation_is_misplaced(previous, self.rows[index].row_type) {
                count += 1;
            }
            index += 1;
        }
        count
    }

    /// Whether the buffer lines do not go down from each row in `first - 1..end` to the next, which covers every pair an insertion at `first..end` created.
    fn lines_ascend_around(&self, first: usize, end: usize) -> bool {
        let mut index = first.max(1);
        while index <= end && index < self.rows.len() {
            if self.rows[index - 1].buf_line > self.rows[index].buf_line {
                return false;
            }
            index += 1;
        }
        true
    }

    /// The source line of every row, by the resident rule: a counting row is on the line that is the sum of the counts before it, and a row that counts for none is on the line of the nearest counting row before it, or line 0. Walks every row, so it is for tests and whole-document readers.
    pub fn resident_lines(&self) -> Vec<u32> {
        let mut lines = Vec::with_capacity(self.rows.len());
        let mut before: u64 = 0;
        let mut current: u64 = 0;
        for row in &self.rows {
            if row.source_lines > 0 {
                current = before;
                before += u64::from(row.source_lines);
            }
            lines.push(current.min(u64::from(u32::MAX)) as u32);
        }
        lines
    }
}

#[cfg(test)]
mod tests {
    use minga_reference::build::{Entry, Sections, Splice, SpliceList, rows_delta};
    use minga_reference::generate::{Rng, content_hash};
    use minga_reference::rows::{anchor_index, apply_splices, source_lines};
    use minga_reference::state::Row as ReferenceRow;
    use minga_wire::Command;

    use super::*;
    use crate::pure::seq::splice as plain_splice;

    /// A row a wrapped resident store may hold: mostly one-line rows, with fold headers of up to four lines, virtual lines, block decorations and wrap continuations.
    fn reference_row(rng: &mut Rng, row_id: u64) -> ReferenceRow {
        let (row_type, source_lines) = match rng.below(10) {
            0..=4 => (0, 1),
            5 => (1, 1 + rng.below(4) as u32),
            6 => (2, 0),
            7 => (3, 0),
            _ => (4, 0),
        };
        let mut row = ReferenceRow {
            row_type,
            row_id,
            buf_line: 0,
            content_hash: 0,
            source_lines,
            text: if rng.chance(20) {
                Vec::new()
            } else {
                format!("row {row_id}").into_bytes()
            },
            spans: Vec::new(),
            inline_objects: Vec::new(),
        };
        row.content_hash = content_hash(&row);
        row
    }

    fn model_row(row: &ReferenceRow) -> Row {
        let mut model = test_row(
            row.row_id,
            row.row_type,
            row.source_lines,
            std::str::from_utf8(&row.text).unwrap(),
        );
        model.content_hash = row.content_hash;
        model
    }

    /// Up to four ascending, disjoint splices of `base`, each deleting and inserting runs that are sometimes one row and sometimes thousands, with fresh row ids from `next_id`.
    fn splice_list(rng: &mut Rng, base: usize, next_id: &mut u64) -> SpliceList {
        let mut splices = Vec::new();
        let mut at = 0usize;
        let mut result = base;
        for _ in 0..1 + rng.below(4) {
            if at > base {
                break;
            }
            let start = at + rng.below((base - at) as u64 / 2 + 1) as usize;
            let left = base - start;
            let delete = match rng.below(4) {
                0 => 0,
                1 => rng.below(left.min(3) as u64 + 1) as usize,
                2 => rng.below(left.min(2_000) as u64 + 1) as usize,
                _ => rng.below(left as u64 + 1) as usize,
            };
            let insert = match rng.below(4) {
                0 => 0,
                1 => 1 + rng.below(3) as usize,
                2 => rng.below(2_000) as usize,
                _ => delete,
            };
            let insert = (0..insert)
                .map(|_| {
                    *next_id += 1;
                    Entry::Full(reference_row(rng, *next_id))
                })
                .collect();
            splices.push(Splice {
                start_index: start as u32,
                delete_count: delete as u32,
                insert,
            });
            result = result - delete + splices.last().map_or(0, |s| s.insert.len());
            // The next splice starts after this one's start, and at or after its end.
            at = start + delete.max(1);
        }
        SpliceList {
            base_row_count: base as u32,
            result_row_count: result as u32,
            splices,
        }
    }

    fn row_splices(list: &SpliceList) -> RowSplices {
        match rows_delta(None, None, Some(list), &Sections::default()) {
            Command::GuiWindowRowsDelta(delta) => {
                delta.row_splices.expect("the command carries splices")
            }
            other => panic!("a rows delta, not {other:?}"),
        }
    }

    /// Both line queries, and anchors resolved through them, agree with the reference's source lines (`minga_reference::rows::source_lines`) and prefix sums of the rows' counts: at every row and line when the store is small, and at sampled ones when it is not.
    fn assert_matches_reference(rng: &mut Rng, store: &RowStore, rows: &[ReferenceRow]) {
        let ids: Vec<u64> = store.rows().iter().map(Row::row_id).collect();
        let want_ids: Vec<u64> = rows.iter().map(|row| row.row_id).collect();
        assert_eq!(ids, want_ids, "the store holds the reference's rows");
        let lines = source_lines(rows);
        let mut prefix = Vec::with_capacity(rows.len() + 1);
        let mut total = 0u64;
        for (index, row) in rows.iter().enumerate() {
            if row.source_lines > 0 {
                // A counting row is on the line that is the sum of the counts before it.
                assert_eq!(u64::from(lines[index]), total);
            }
            prefix.push(total);
            total += u64::from(row.source_lines);
        }
        prefix.push(total);
        assert_eq!(store.line_total(), total);
        let samples = 200usize;
        let indexes: Vec<usize> = if rows.len() <= samples {
            (0..=rows.len() + 1).collect()
        } else {
            (0..samples)
                .map(|_| rng.below(rows.len() as u64 + 2) as usize)
                .collect()
        };
        for index in indexes {
            assert_eq!(
                store.lines_before(index as u64),
                prefix[index.min(rows.len())],
                "lines before row {index}"
            );
        }
        let probes: Vec<u64> = if total <= samples as u64 {
            (0..=total + 1).collect()
        } else {
            (0..samples)
                .map(|_| rng.below(total + 2))
                .chain([0, total - 1, total])
                .collect()
        };
        // The counting rows in order, with the line each is on by the reference; their lines ascend, so the one whose lines include a line is found by bisection.
        let counting: Vec<(u64, u64, usize)> = rows
            .iter()
            .enumerate()
            .filter(|(_, row)| row.source_lines > 0)
            .map(|(index, row)| {
                let line = u64::from(lines[index]);
                (line, line + u64::from(row.source_lines), index)
            })
            .collect();
        for (probe, line) in probes.into_iter().enumerate() {
            let at = counting.partition_point(|(_, end, _)| *end <= line);
            let want = counting.get(at).map(|(start, _, index)| LinePosition {
                index: *index as u64,
                lines_before: *start,
            });
            assert_eq!(store.group_of_line(line), want, "group of line {line}");
            // The reference resolves an anchor by a scan of the whole store, so only some probes check one.
            if probe % 10 == 0
                && let Ok(line) = u32::try_from(line)
            {
                let offset = rng.below(3) as u32;
                assert_eq!(
                    store.resolve_anchor(line, offset).map(|anchor| anchor.row),
                    anchor_index(rows, line, offset),
                    "anchor of line {line} offset {offset}"
                );
            }
        }
    }

    /// Generated splice lists applied through `RowStore::splice`, beside the reference's `apply_splices`: after every list, both line queries equal the reference's lines and the prefix sums of the counts, and the store taken before the splice still answers for its own rows.
    #[test]
    fn line_queries_match_the_reference_after_generated_splices() {
        for seed in 0..10u64 {
            let mut rng = Rng::new(0x5947 ^ seed);
            let len = match seed % 3 {
                0 => rng.below(40) as usize,
                1 => rng.below(2_500) as usize,
                _ => rng.below(25_000) as usize,
            };
            let mut next_id = 0u64;
            let mut rows: Vec<ReferenceRow> = (0..len)
                .map(|_| {
                    next_id += 1;
                    reference_row(&mut rng, next_id)
                })
                .collect();
            let mut store =
                RowStore::build(rows.iter().map(model_row), StoreMode::ResidentWrapped).unwrap();
            assert_matches_reference(&mut rng, &store, &rows);
            for _ in 0..60 {
                let list = splice_list(&mut rng, rows.len(), &mut next_id);
                let splices = row_splices(&list);
                let next_rows = apply_splices(&rows, &splices).expect("the reference applies it");
                let (next, moved) = store
                    .splice(&splices, StoreMode::ResidentWrapped)
                    .expect("the store applies it");
                assert_eq!(moved.len(), list.splices.len());
                assert_matches_reference(&mut rng, &next, &next_rows);
                assert_matches_reference(&mut rng, &store, &rows);
                store = next;
                rows = next_rows;
            }
        }
    }

    /// The `imbl` instance of the splice returns what the `Vec` instance returns, for every splice of every sequence up to six items: the statement the proofs ticket proves the `Vec` side of.
    #[test]
    fn the_imbl_splice_equals_the_vec_splice() {
        for len in 0..=6u32 {
            let plain: Vec<u32> = (0..len).collect();
            for count in 0..=3u32 {
                let inserted: Vec<u32> = (100..100 + count).collect();
                for start in 0..=len as usize + 1 {
                    for delete in 0..=len as usize + 1 {
                        let want = plain_splice(plain.clone(), start, delete, inserted.clone());
                        let got = plain_splice(
                            Vector::from(plain.clone()),
                            start,
                            delete,
                            Vector::from(inserted.clone()),
                        )
                        .map(|(rows, removed)| {
                            (
                                rows.into_iter().collect::<Vec<_>>(),
                                removed.into_iter().collect::<Vec<_>>(),
                            )
                        });
                        assert_eq!(
                            got, want,
                            "len {len} start {start} delete {delete} insert {count}"
                        );
                    }
                }
            }
        }
    }
}
