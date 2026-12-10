//! The transcript rule of `gui_agent_transcript` (0x86) and `gui_subagent_peek_transcript` (0xB0) over plain values: whether an append fits the held transcript, and what it leaves.
//!
//! The rule is the reference model's (`rust/reference/src/conversation.rs`, `apply_transcript`), which follows macOS (`macos/Sources/Views/Agent/AgentChatState.swift` lines 1044 to 1082 for the fit, and 407 to 425 for the order of the cut). A full replace always fits and needs nothing here. `crate::conversation` applies `append` to the `imbl` store, so a streaming patch shares every message it keeps with the transcript before it.

use super::seq::Seq;

/// A message store `append` can cut and extend: a `Seq` that can also add a few items at its end without touching what it holds.
///
/// It is its own method and not `Seq::join` because the two cost differently on a shared `imbl::Vector`: `join` concatenates two trees, which rebalances the nodes where they meet and copied about 39 KB of a 10,000-message transcript to add one message, where pushing the message onto the back copies only the last leaf.
pub trait Messages: Seq {
    /// Adds the items of `added` at the end, in order.
    fn extend_back(&mut self, added: Self);
}

impl<T> Messages for Vec<T> {
    fn extend_back(&mut self, mut added: Vec<T>) {
        self.append(&mut added)
    }
}

/// Whether an append fits the held transcript, checked in this order: the transcript is seeded (a full replace has set it), the append's epoch is the held one, and the transcript holds at least `trim_front + base_count` messages. The sum is taken in `u64`, so two large counts do not wrap into a fit.
pub fn append_fits(
    seeded: bool,
    held_epoch: u32,
    held_len: usize,
    epoch: u32,
    trim_front: u32,
    base_count: u32,
) -> bool {
    if !seeded || epoch != held_epoch {
        return false;
    }
    (trim_front as u64) + (base_count as u64) <= held_len as u64
}

/// What an append that fits leaves of `held`: the first `trim_front` messages dropped, the next `base_count` kept, everything after them dropped, and `added` at the end, in order. `trim_front + base_count` is at most `held.length()`, which `append_fits` checks.
///
/// The cut is positional, as on macOS: an id already among the kept messages is added again, not patched in place.
pub fn append<S: Messages>(mut held: S, trim_front: usize, base_count: usize, added: S) -> S {
    let _dropped_tail = held.split_tail(trim_front + base_count);
    let mut kept = if trim_front == 0 {
        held
    } else {
        held.split_tail(trim_front)
    };
    kept.extend_back(added);
    kept
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_append_fits_a_seeded_transcript_of_its_epoch_that_is_long_enough() {
        assert!(append_fits(true, 7, 3, 7, 1, 2));
        assert!(append_fits(true, 7, 0, 7, 0, 0));
        assert!(
            !append_fits(false, 0, 0, 0, 0, 0),
            "before any full replace"
        );
        assert!(!append_fits(true, 7, 3, 8, 0, 0), "another epoch");
        assert!(!append_fits(true, 7, 3, 7, 2, 2), "too short");
        assert!(
            !append_fits(true, 7, 3, 7, u32::MAX, u32::MAX),
            "the sum does not wrap"
        );
    }

    #[test]
    fn an_append_trims_keeps_cuts_and_adds() {
        assert_eq!(append(vec![1, 2, 3, 4, 5], 1, 2, vec![9]), vec![2, 3, 9]);
        assert_eq!(append(vec![1, 2, 3], 0, 2, vec![30]), vec![1, 2, 30]);
        assert_eq!(append(vec![1, 2, 3], 0, 1, Vec::new()), vec![1]);
        assert_eq!(append(vec![1, 2, 3], 3, 0, vec![4]), vec![4]);
        assert_eq!(append(vec![1, 2], 0, 2, vec![2]), vec![1, 2, 2]);
    }

    #[test]
    fn the_imbl_append_equals_the_vec_append() {
        for len in 0..=6usize {
            let plain: Vec<u32> = (0..len as u32).collect();
            for trim in 0..=len {
                for keep in 0..=len - trim {
                    for count in 0..=2u32 {
                        let added: Vec<u32> = (100..100 + count).collect();
                        let want = append(plain.clone(), trim, keep, added.clone());
                        let got = append(
                            imbl::Vector::from(plain.clone()),
                            trim,
                            keep,
                            imbl::Vector::from(added),
                        );
                        assert_eq!(
                            got.into_iter().collect::<Vec<_>>(),
                            want,
                            "len {len} trim {trim} keep {keep} add {count}"
                        );
                    }
                }
            }
        }
    }
}
