//! Finding the row a resident scroll anchor names, by walking from a known position instead of from the first row.
//!
//! A resident store's rows carry source-line counts, and a row's source line is the sum of the counts before it (`rust/reference/src/rows.rs`, `source_lines` and `anchor_index`). The anchor is a source line and a visual-row offset. A one-row delta to a 100,000-row window must not sum 100,000 counts, so the model keeps, per window, one position whose `lines_before` it knows exactly (the counting row of the last anchor, moved by every splice in front of it) and walks from there. The walk costs the distance between the old and the new anchor, which is a page when the BEAM scrolls and nothing when it does not.
//!
//! Each function holds one loop, so Aeneas can translate them; `LineCounts` is implemented for `Vec<u32>` here and for the `imbl` rows in `crate::store`.

/// Read access to the source-line count of each row.
pub trait LineCounts {
    /// The number of rows.
    fn row_count(&self) -> u64;
    /// The source-line count of row `index`, which is less than `row_count()`.
    fn source_lines_at(&self, index: u64) -> u32;
}

impl LineCounts for Vec<u32> {
    fn row_count(&self) -> u64 {
        self.len() as u64
    }

    fn source_lines_at(&self, index: u64) -> u32 {
        self[index as usize]
    }
}

/// A row and the number of source lines in the rows before it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinePosition {
    pub index: u64,
    pub lines_before: u64,
}

/// Where an anchor resolved: the counting row of its line's group, and the anchor row.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ResolvedAnchor {
    /// The row that starts the source line the anchor names. A later walk starts here.
    pub group: LinePosition,
    /// The row the anchor names: the group's first row plus the visual-row offset.
    pub row: u64,
}

/// Walks back from `from` until the rows before it hold at most `line` source lines. `from.index` is at most `row_count()`.
pub fn back_to_line<L: LineCounts>(rows: &L, from: LinePosition, line: u64) -> LinePosition {
    let mut position = from;
    while position.index > 0 && position.lines_before > line {
        position.index -= 1;
        let count = rows.source_lines_at(position.index) as u64;
        position.lines_before = if count > position.lines_before {
            0
        } else {
            position.lines_before - count
        };
    }
    position
}

/// The counting row whose lines include `line`, walking forward from `from`, whose `lines_before` is at most `line`. `None` when the store has fewer lines, or when `from.lines_before` is above `line`, which no exact position before `line` has.
///
/// The walk stops before a row would take `lines_before` past `line`, so it compares `line - lines_before` with the row's count and never adds past `line`.
pub fn group_of_line<L: LineCounts>(
    rows: &L,
    from: LinePosition,
    line: u64,
) -> Option<LinePosition> {
    let mut position = from;
    while position.index < rows.row_count() && position.lines_before <= line {
        let count = rows.source_lines_at(position.index) as u64;
        if count > 0 && line - position.lines_before < count {
            return Some(position);
        }
        position.lines_before += count;
        position.index += 1;
    }
    None
}

/// Whether no row after `group_row`, up to and including `anchor`, starts a new source line, so the anchor row is still on the group's first line.
pub fn stays_in_group<L: LineCounts>(rows: &L, group_row: u64, anchor: u64) -> bool {
    let mut index = group_row;
    while index < anchor {
        index += 1;
        if rows.source_lines_at(index) > 0 {
            return false;
        }
    }
    true
}

/// The row a resident anchor (`line`, `offset`) names, found by walking from `hint`: the first row of the group that holds `line`, plus `offset` rows, as long as that row is still on the group's first line. Line 0's group starts at row 0, so it also holds the rows before its counting row. `None` when the store has no such line or the offset leaves the line.
///
/// `hint` must be a row of the store, or the end, with its exact `lines_before`; a hint past the end is ignored. No sum can wrap: a hint whose `lines_before` is above every line before it finds no group, and an offset that would pass the end of the store, or of `u64`, names no row.
pub fn resolve_anchor<L: LineCounts>(
    rows: &L,
    hint: LinePosition,
    line: u32,
    offset: u32,
) -> Option<ResolvedAnchor> {
    let start = if hint.index > rows.row_count() {
        LinePosition::default()
    } else {
        hint
    };
    let line = line as u64;
    let from = back_to_line(rows, start, line);
    let group = group_of_line(rows, from, line)?;
    let first_index = if group.lines_before == 0 {
        0
    } else {
        group.index
    };
    let offset = offset as u64;
    let row_count = rows.row_count();
    if offset >= row_count || first_index >= row_count - offset {
        return None;
    }
    let row = first_index + offset;
    if !stays_in_group(rows, group.index, row) {
        return None;
    }
    Some(ResolvedAnchor { group, row })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The reference's `anchor_index`, restated over counts, for comparison.
    fn by_scan(counts: &[u32], line: u32, offset: u32) -> Option<u64> {
        let mut lines = Vec::new();
        let (mut before, mut current) = (0u64, 0u64);
        for count in counts {
            if *count > 0 {
                current = before;
                before += *count as u64;
            }
            lines.push(current);
        }
        let mut before = 0u64;
        for (index, count) in counts.iter().enumerate() {
            let count = *count as u64;
            if count > 0 && (line as u64) < before + count {
                let first = if before == 0 { 0 } else { index as u64 };
                let anchor = first + offset as u64;
                if anchor < counts.len() as u64 && lines[anchor as usize] == before {
                    return Some(anchor);
                }
                return None;
            }
            before += count;
        }
        None
    }

    /// Every hint that is a real position gives the answer a scan from row 0 gives.
    #[test]
    fn walking_from_any_hint_matches_a_scan() {
        let stores: [&[u32]; 5] = [
            &[1, 1, 1],
            &[0, 1, 0, 1, 1, 0, 0],
            &[2, 0, 1, 3, 0],
            &[0, 0],
            &[],
        ];
        for counts in stores {
            let rows: Vec<u32> = counts.to_vec();
            let mut hints = vec![LinePosition::default()];
            let mut before = 0;
            for (index, count) in counts.iter().enumerate() {
                before += *count as u64;
                hints.push(LinePosition {
                    index: index as u64 + 1,
                    lines_before: before,
                });
            }
            for hint in &hints {
                for line in 0..8 {
                    for offset in 0..4 {
                        let walked = resolve_anchor(&rows, *hint, line, offset).map(|a| a.row);
                        assert_eq!(
                            walked,
                            by_scan(counts, line, offset),
                            "{counts:?} hint {hint:?} line {line} offset {offset}"
                        );
                    }
                }
            }
        }
    }

    /// `u64::MAX` rows that `LineCounts` reports without holding them: row 0 and the second-to-last row each start one source line, and every other row continues the line before it.
    struct Huge;

    impl LineCounts for Huge {
        fn row_count(&self) -> u64 {
            u64::MAX
        }

        fn source_lines_at(&self, index: u64) -> u32 {
            if index == 0 || index == u64::MAX - 1 {
                1
            } else {
                0
            }
        }
    }

    /// A hint whose `lines_before` is `u64::MAX` used to overflow `lines_before + count`; it now finds no group. A group at the end of `u64` used to overflow `first_index + offset`, and a group row of `u64::MAX` overflowed `group_row + 1`; the anchor is now refused, and the group check holds with no row to read.
    #[test]
    fn an_anchor_whose_sums_overflow_is_refused() {
        let hint = LinePosition {
            index: 0,
            lines_before: u64::MAX,
        };
        assert_eq!(resolve_anchor(&vec![1, 1, 1], hint, 0, 0), None);
        assert_eq!(group_of_line(&vec![1, 1, 1], hint, 0), None);
        // Line 1 starts at the second-to-last row, and the hint is exactly there, so the walk reads one row.
        let last_line = LinePosition {
            index: u64::MAX - 1,
            lines_before: 1,
        };
        assert_eq!(resolve_anchor(&Huge, last_line, 1, 2), None);
        assert_eq!(resolve_anchor(&Huge, last_line, 1, 1), None);
        assert_eq!(
            resolve_anchor(&Huge, last_line, 1, 0),
            Some(ResolvedAnchor {
                group: last_line,
                row: u64::MAX - 1,
            })
        );
        assert!(stays_in_group(&Huge, u64::MAX, u64::MAX));
    }
}
