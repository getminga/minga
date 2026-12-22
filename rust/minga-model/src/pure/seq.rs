//! The one splice every store in the model uses, written over a small trait so the same function runs on `Vec` and on `imbl::Vector`.
//!
//! The model keeps rows, guide levels, diagnostics and annotations in `imbl::Vector`, which shares the chunks a splice does not touch. Aeneas cannot see inside `imbl`, so the proofs ticket states the splice over `Vec`, which it can translate, and a test checks that the `imbl` instance (`crate::store`) returns the same sequence for every small input, as `rust/proofs/aeneas/imbl_trial` does for the trial.

/// A sequence that can be cut in two and joined.
pub trait Seq: Sized {
    /// The number of items.
    fn length(&self) -> usize;
    /// Keeps the first `at` items and returns the rest. `at` is at most `length()`.
    fn split_tail(&mut self, at: usize) -> Self;
    /// Appends `other`.
    fn join(&mut self, other: Self);
    /// Replaces the items from `at` on with the items of `from`, one for one, and returns the items it replaced. `at + from.length()` is at most `length()`.
    ///
    /// A replacement leaves the length alone, so a shared sequence can do it in place, copying only the path to each item it changes; `split_tail` and `join` cannot, because joining two trees rebalances the leaves where they meet.
    fn overwrite(&mut self, at: usize, from: Self) -> Self;
}

impl<T> Seq for Vec<T> {
    fn length(&self) -> usize {
        self.len()
    }

    fn split_tail(&mut self, at: usize) -> Vec<T> {
        self.split_off(at)
    }

    fn join(&mut self, mut other: Vec<T>) {
        self.append(&mut other)
    }

    fn overwrite(&mut self, at: usize, mut from: Vec<T>) -> Vec<T> {
        let mut replaced = self.split_off(at);
        let mut rest = replaced.split_off(from.len());
        self.append(&mut from);
        self.append(&mut rest);
        replaced
    }
}

/// Replaces the `delete` items at `start` with `inserted`. Returns the new sequence and the items it removed, or `None` when the range is not inside `seq`.
///
/// The items that only change are overwritten in place; the sequence is cut and joined only for the items that are inserted or deleted beyond those, and not at all for a splice that replaces as many items as it deletes.
pub fn splice<S: Seq>(mut seq: S, start: usize, delete: usize, mut inserted: S) -> Option<(S, S)> {
    if start > seq.length() {
        return None;
    }
    if delete > seq.length() - start {
        return None;
    }
    let same = if delete < inserted.length() {
        delete
    } else {
        inserted.length()
    };
    let extra = inserted.split_tail(same);
    let mut removed = seq.overwrite(start, inserted);
    if delete == same && extra.length() == 0 {
        return Some((seq, removed));
    }
    let mut deleted = seq.split_tail(start + same);
    let rest = deleted.split_tail(delete - same);
    seq.join(extra);
    seq.join(rest);
    removed.join(deleted);
    Some((seq, removed))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splices_a_vec() {
        let (rows, removed) = splice(vec![1, 2, 3, 4], 1, 2, vec![9]).unwrap();
        assert_eq!(rows, vec![1, 9, 4]);
        assert_eq!(removed, vec![2, 3]);
        let (rows, removed) = splice(vec![1, 2, 3, 4], 1, 1, vec![8, 9]).unwrap();
        assert_eq!(rows, vec![1, 8, 9, 3, 4]);
        assert_eq!(removed, vec![2]);
        let (rows, removed) = splice(vec![1, 2, 3, 4], 1, 2, vec![9, 8]).unwrap();
        assert_eq!(rows, vec![1, 9, 8, 4]);
        assert_eq!(removed, vec![2, 3]);
        assert!(splice(vec![1], 2, 0, Vec::new()).is_none());
        assert!(splice(vec![1], 1, 1, Vec::new()).is_none());
    }
}
