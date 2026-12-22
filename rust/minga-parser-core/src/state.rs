//! Proven budget arithmetic and edit-length validation.

use crate::types::EditDelta;

/// Per-frame microsecond budget state (`set_budget` 0x44).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BudgetState {
    /// `None` means unlimited (`set_budget(0)` or no `set_budget` in the current frame).
    pub limit_micros: Option<u64>,
    pub spent_micros: u64,
}

impl BudgetState {
    /// Unlimited budget with zero elapsed microseconds.
    pub fn unlimited() -> Self {
        Self {
            limit_micros: None,
            spent_micros: 0,
        }
    }

    /// Installs a millisecond limit (`0` means unlimited) and resets elapsed microseconds.
    pub fn set_milliseconds(&mut self, milliseconds: u32) {
        self.limit_micros = if milliseconds == 0 {
            None
        } else {
            Some(u64::from(milliseconds) * 1_000)
        };
        self.spent_micros = 0;
    }

    /// Returns `true` if adding `additional_micros` would exceed the active limit.
    pub fn is_exceeded_after(&self, additional_micros: u64) -> bool {
        match self.limit_micros {
            None => false,
            Some(limit) => {
                if self.spent_micros >= limit {
                    true
                } else {
                    additional_micros > limit - self.spent_micros
                }
            }
        }
    }

    /// Adds `additional_micros` using overflow-safe comparison and returns whether the budget is exceeded.
    pub fn charge(&mut self, additional_micros: u64) -> bool {
        let exceeded = self.is_exceeded_after(additional_micros);
        if additional_micros > u64::MAX - self.spent_micros {
            self.spent_micros = u64::MAX;
        } else {
            self.spent_micros += additional_micros;
        }
        exceeded
    }
}

/// Validates a sequence of `EditDelta`s against `initial_len`, returning the resulting source length.
///
/// Rejects any delta where `old_end_byte < start_byte` or `old_end_byte > current_len`,
/// or where the resulting byte length would overflow `usize`.
pub fn validate_edit_deltas(initial_len: usize, edits: &[EditDelta]) -> Option<usize> {
    let mut len = initial_len;
    let mut index = 0;
    while index < edits.len() {
        let delta = match edits.get(index) {
            Some(d) => d,
            None => return None,
        };
        if delta.old_end_byte < delta.start_byte {
            return None;
        }
        let start = delta.start_byte as usize;
        let old_end = delta.old_end_byte as usize;
        if old_end > len {
            return None;
        }
        let deleted = old_end - start;
        let after_delete = len - deleted;
        let inserted = delta.text.len();
        if inserted > usize::MAX - after_delete {
            return None;
        }
        len = after_delete + inserted;
        index += 1;
    }
    Some(len)
}
