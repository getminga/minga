//! Committed source-line history for rebasing pending frontend scroll targets.

use std::collections::VecDeque;

use minga_model::window::SourceLineShift;

#[derive(Debug, Clone)]
struct EditRecord {
    from_seq: u64,
    to_seq: u64,
    shifts: Vec<SourceLineShift>,
}

/// A pane's bounded suffix of contiguous, exactly known buffer transitions.
#[derive(Debug, Clone)]
pub struct ScrollEditHistory {
    limit: usize,
    records: VecDeque<EditRecord>,
}

impl ScrollEditHistory {
    /// Retains up to `limit` transitions. The limit must be nonzero.
    pub fn new(limit: usize) -> Self {
        assert!(limit > 0);
        Self {
            limit,
            records: VecDeque::new(),
        }
    }

    /// Forgets all transitions after a presentation reset or pane removal.
    pub fn clear(&mut self) {
        self.records.clear();
    }

    /// Records an admitted transition. `Some(&[])` means no lines shifted; `None` means the shift is unknown.
    pub fn record(&mut self, from_seq: u64, to_seq: u64, shifts: Option<&[SourceLineShift]>) {
        if from_seq == to_seq {
            return;
        }
        let Some(shifts) = shifts.filter(|_| from_seq < to_seq) else {
            self.clear();
            return;
        };
        if self
            .records
            .back()
            .is_some_and(|last| last.to_seq != from_seq)
        {
            self.clear();
        }
        if self.records.len() == self.limit {
            self.records.pop_front();
        }
        self.records.push_back(EditRecord {
            from_seq,
            to_seq,
            shifts: shifts.to_vec(),
        });
    }

    /// Rebases through the latest recorded sequence, or clamps the original line if any transition is missing.
    pub fn rebase(&self, line: u32, from_seq: u64, to_seq: u64, max_fallback_line: u32) -> u32 {
        if from_seq == to_seq {
            return line;
        }
        if self.records.back().is_none_or(|last| last.to_seq != to_seq) {
            return line.min(max_fallback_line);
        }
        let Some(start) = self
            .records
            .iter()
            .position(|record| record.from_seq == from_seq)
        else {
            return line.min(max_fallback_line);
        };
        self.records
            .iter()
            .skip(start)
            .flat_map(|record| &record.shifts)
            .fold(line, |line, shift| {
                shift.shifted_line(line, shift.new_last_text_line)
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn splice(
        start_line: u32,
        deleted_lines: u32,
        inserted_lines: u32,
        previous_last_text_line: u32,
        new_last_text_line: u32,
    ) -> SourceLineShift {
        SourceLineShift {
            start_line,
            deleted_lines,
            inserted_lines,
            previous_last_text_line,
            new_last_text_line,
        }
    }

    #[test]
    fn contiguous_commits_apply_each_splices_own_eof_bound() {
        let mut history = ScrollEditHistory::new(4);
        history.record(10, 11, Some(&[splice(5, 1, 1, 5, 4)]));
        history.record(11, 12, Some(&[splice(4, 0, 2, 4, 6)]));

        assert_eq!(history.rebase(5, 10, 12, 6), 6);
        assert_eq!(history.rebase(4, 11, 12, 6), 6);
        assert_eq!(history.rebase(3, 10, 12, 6), 3);
    }

    #[test]
    fn exact_empty_transition_connects_history_but_unknown_transition_does_not() {
        let mut history = ScrollEditHistory::new(4);
        history.record(1, 2, Some(&[splice(0, 0, 4, 10, 14)]));
        history.record(2, 3, Some(&[]));
        assert_eq!(history.rebase(6, 1, 3, 14), 10);
        assert_eq!(history.rebase(6, 2, 3, 14), 6);

        history.record(3, 4, None);
        history.record(4, 5, Some(&[splice(0, 0, 2, 12, 14)]));
        assert_eq!(history.rebase(6, 1, 5, 14), 6);
        assert_eq!(history.rebase(15, 1, 5, 14), 14);
        assert_eq!(history.rebase(6, 4, 5, 14), 8);
    }

    #[test]
    fn eviction_and_gaps_fall_back_without_reusing_partial_history() {
        let mut history = ScrollEditHistory::new(2);
        let shifts = [splice(0, 0, 2, 10, 12)];
        history.record(1, 2, Some(&shifts));
        history.record(2, 3, Some(&shifts));
        history.record(3, 4, Some(&shifts));
        assert_eq!(history.rebase(5, 1, 4, 12), 5);
        assert_eq!(history.rebase(5, 2, 4, 12), 9);

        history.record(5, 6, Some(&shifts));
        assert_eq!(history.rebase(5, 2, 6, 12), 5);
        assert_eq!(history.rebase(5, 5, 6, 12), 7);
        assert_eq!(history.rebase(5, 5, 7, 12), 5);
    }

    #[test]
    fn repeat_observation_preserves_history_but_reset_and_rollback_clear_it() {
        let mut history = ScrollEditHistory::new(2);
        let shifts = [splice(0, 0, 2, 10, 12)];
        history.record(1, 2, Some(&shifts));
        history.record(2, 2, None);
        assert_eq!(history.rebase(10, 1, 2, 12), 12);
        assert_eq!(history.rebase(13, 2, 2, 12), 13);

        history.clear();
        history.record(2, 3, Some(&shifts));
        assert_eq!(history.rebase(10, 1, 3, 12), 10);
        history.record(3, 1, Some(&shifts));
        assert_eq!(history.rebase(10, 2, 3, 12), 10);
    }
}
